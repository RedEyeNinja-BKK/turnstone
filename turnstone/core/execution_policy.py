"""Workstream execution circuit breaker — bounded repetition and no-progress detection.

This module provides a shared execution policy covering Bash, MCP and other tools.
It reuses existing cancellation, task-agent limits, completion recovery and budget
mechanisms rather than introducing new orchestration.

The breaker detects:
- Equivalent consecutive tool errors (normalized signatures)
- Equivalent no-progress calls (rc != 0, unchanged observable result)
- Repeated successful operations with unchanged observable results
- Short alternating repetition cycles
- Tool-call and model-turn budgets per execution segment

All state is workstream-scoped and survives compaction/delegation boundaries.
Enforcement occurs at pre-dispatch (tool preparation) and post-result observation.
"""

from __future__ import annotations

import hashlib
import json
import re
import threading
from collections import deque
from dataclasses import dataclass, field
from typing import TYPE_CHECKING, Any, Optional

from turnstone.core.log import get_logger

if TYPE_CHECKING:
    from turnstone.core.session import Session

log = get_logger(__name__)


# Conservative test defaults (proposed configurable values, not production settings)
_DEFAULT_MAX_EQUIVALENT_ERRORS = 3
_DEFAULT_MAX_NO_PROGRESS = 5
_DEFAULT_MAX_TOOL_CALLS_PER_SEGMENT = 100
_DEFAULT_MAX_MODEL_TURNS_PER_SEGMENT = 50
_DEFAULT_ALTERNATING_CYCLE_WINDOW = 4  # e.g., A,B,A,B pattern
_DEFAULT_SAME_RESULT_SUCCESS_LIMIT = 5


# Regex to normalize transient paths and generated identifiers in command/error text
# Only normalize temp script paths (vary per invocation)
_TEMP_PATH_RE = re.compile(r'/tmp/tmp[a-zA-Z0-9_]+\.sh')
_SCRIPT_PATH_RE = re.compile(r'/tmp/tmp[a-zA-Z0-9_]+\.sh')
# UUID and HEX are NOT normalized in commands - they represent distinct resources
_UUID_RE = re.compile(r'[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}')
_HEX_RE = re.compile(r'\b[a-f0-9]{16,}\b')
# Background shell handles are NOT normalized in commands - they represent distinct sessions
_BACKGROUND_SHELL_RE = re.compile(r'bash_\d+')  # Kept for normalization

# Echo-specific normalization (for literal echo with changing counter, quoted or unquoted)
_ECHO_COUNTER_RE = re.compile(r'echo\s+["\']?([^"\']*?)(\d{1,})([^"\']*?)["\']?')
# Echo output normalization (for echo command output with changing counter)
_ECHO_OUTPUT_RE = re.compile(r'(--- host_exec echo test )\d+( ---)')


def normalize_command_for_comparison(command: str) -> str:
    """Normalize a command for semantic equivalence comparison.

    Preserves genuinely different operations while collapsing incidental
    changing counters, temporary paths, and generated identifiers.
    Does NOT indiscriminately remove all numbers or filenames.
    """
    normalized = command
    # Replace temp script paths FIRST (more specific) - vary per invocation
    # Use a placeholder that won't be re-matched by the generic temp path regex
    normalized = _SCRIPT_PATH_RE.sub('__TMP_SCRIPT__', normalized)
    # Replace other temp paths (catch-all for /tmp/xxx not already handled)
    normalized = _TEMP_PATH_RE.sub('/tmp/PATH', normalized)
    # Restore the script placeholder to its canonical form
    normalized = normalized.replace('__TMP_SCRIPT__', '/tmp/tmpSCRIPT.sh')
    # Background shell handles are NOT normalized - they represent distinct sessions
    # normalized = _BACKGROUND_SHELL_RE.sub('bash_N', normalized)  # Disabled - shell IDs represent distinct sessions
    # UUIDs and HEX are NOT normalized in commands - they represent distinct resources
    # normalized = _UUID_RE.sub('UUID', normalized)  # Disabled - UUIDs represent distinct resources
    # normalized = _HEX_RE.sub('HEX', normalized)  # Disabled - hashes represent distinct resources
    # Numbers in commands are NOT normalized - they represent ports, limits, IDs, hashes
    # _NUMBER_RE_CMD.sub('NUM', normalized)  # Disabled - numbers represent meaningful values
    # Echo-specific: normalize literal echo with changing counter in string
    # e.g., echo "host_exec echo test 29" -> echo "host_exec echo test NUM"
    # Handles both quoted and unquoted echo
    normalized = _ECHO_COUNTER_RE.sub(r'echo "\1NUM\3"', normalized)
    return normalized.strip()


def normalize_error_for_comparison(error_text: str) -> str:
    """Normalize an error/stderr/stdout text for semantic equivalence comparison."""
    if not error_text:
        return ''
    normalized = error_text
    # Same normalizations as command plus temp paths in error output
    # Use placeholder to protect script path from generic temp path regex
    normalized = _SCRIPT_PATH_RE.sub('__TMP_SCRIPT__', normalized)
    normalized = _TEMP_PATH_RE.sub('/tmp/PATH', normalized)
    # Restore the script placeholder to its canonical form
    normalized = normalized.replace('__TMP_SCRIPT__', '/tmp/tmpSCRIPT.sh')
    normalized = _BACKGROUND_SHELL_RE.sub('bash_N', normalized)
    normalized = _UUID_RE.sub('UUID', normalized)
    normalized = _HEX_RE.sub('HEX', normalized)
    # Normalize all numbers (1+ digits) in output/error
    normalized = re.sub(r'\b\d+\b', 'NUM', normalized)
    # Echo-specific: normalize echo output with changing counter
    # e.g., "--- host_exec echo test 29 ---" -> "--- host_exec echo test NUM ---"
    normalized = _ECHO_OUTPUT_RE.sub(r'\1NUM\2', normalized)
    # Collapse whitespace
    normalized = re.sub(r'\s+', ' ', normalized)
    return normalized.strip()[:500]  # Bound length


def compute_tool_signature(tool_name: str, command_or_args: str, error_text: str = '', rc: int = 0) -> str:
    """Compute a stable signature for a tool execution.

    Combines tool name, normalized command/args, normalized error, and exit code.
    Used for detecting equivalent repetitions.
    """
    norm_cmd = normalize_command_for_comparison(command_or_args)
    norm_err = normalize_error_for_comparison(error_text)
    # Include rc in signature so success vs failure is distinguished
    signature_data = f'{tool_name}|{norm_cmd}|{norm_err}|{rc}'
    return hashlib.sha256(signature_data.encode()).hexdigest()[:16]


def compute_result_signature(tool_name: str, command_or_args: str, stdout: str, stderr: str, rc: int) -> str:
    """Compute a signature for a successful tool result to detect unchanged results."""
    norm_cmd = normalize_command_for_comparison(command_or_args)
    norm_out = normalize_error_for_comparison(stdout)
    norm_err = normalize_error_for_comparison(stderr)
    signature_data = f'{tool_name}|{norm_cmd}|{norm_out}|{norm_err}|{rc}'
    return hashlib.sha256(signature_data.encode()).hexdigest()[:16]


@dataclass
class ExecutionSegmentState:
    """Per-execution-segment state that survives compaction and delegation.

    An execution segment is a bounded sequence of model turns and tool calls
    within one workstream, demarcated by generation boundaries.
    """
    tool_call_count: int = 0
    model_turn_count: int = 0
    # Equivalent error tracking: signature -> consecutive count
    equivalent_errors: dict[str, int] = field(default_factory=dict)
    last_error_signature: Optional[str] = None
    # No-progress tracking: signature -> count of consecutive rc!=0 with same observable result
    no_progress_counts: dict[str, int] = field(default_factory=dict)
    # Unchanged success tracking: result_signature -> count
    unchanged_success_counts: dict[str, int] = field(default_factory=dict)
    # Alternating pattern detection: recent signature sequence
    recent_signatures: deque = field(default_factory=lambda: deque(maxlen=10))
    # Whether the breaker has tripped for this segment
    tripped: bool = False
    trip_reason: Optional[str] = None

    def reset_counters(self) -> None:
        """Reset per-segment counters (called at segment boundary)."""
        self.tool_call_count = 0
        self.model_turn_count = 0
        self.equivalent_errors.clear()
        self.last_error_signature = None
        self.no_progress_counts.clear()
        self.unchanged_success_counts.clear()
        self.recent_signatures.clear()
        self.tripped = False
        self.trip_reason = None


class WorkstreamExecutionPolicy:
    """Shared workstream execution policy with circuit breaker.

    State is attached to the Session (workstream) and survives compaction
    and delegation. Enforcement happens at:
    - Pre-dispatch: during tool preparation (_prepare_tool)
    - Post-result: after tool execution (_report_tool_result / _finalize_stream_result)
    """

    def __init__(
        self,
        max_equivalent_errors: int = _DEFAULT_MAX_EQUIVALENT_ERRORS,
        max_no_progress: int = _DEFAULT_MAX_NO_PROGRESS,
        max_tool_calls_per_segment: int = _DEFAULT_MAX_TOOL_CALLS_PER_SEGMENT,
        max_model_turns_per_segment: int = _DEFAULT_MAX_MODEL_TURNS_PER_SEGMENT,
        alternating_cycle_window: int = _DEFAULT_ALTERNATING_CYCLE_WINDOW,
        same_result_success_limit: int = _DEFAULT_SAME_RESULT_SUCCESS_LIMIT,
    ):
        self.max_equivalent_errors = max_equivalent_errors
        self.max_no_progress = max_no_progress
        self.max_tool_calls_per_segment = max_tool_calls_per_segment
        self.max_model_turns_per_segment = max_model_turns_per_segment
        self.alternating_cycle_window = alternating_cycle_window
        self.same_result_success_limit = same_result_success_limit

        # Per-workstream state (keyed by ws_id)
        self._state: dict[str, ExecutionSegmentState] = {}
        self._lock = threading.Lock()

        # Configurable exceptions for legitimate patterns
        self._polling_tools = frozenset({'bash_output', 'watch', 'recall'})
        self._batch_tools = frozenset({'task_agent', 'spawn_batch'})
        self._background_tools = frozenset({'bash'})  # when run_in_background=True

    def _get_state(self, ws_id: str) -> ExecutionSegmentState:
        with self._lock:
            if ws_id not in self._state:
                self._state[ws_id] = ExecutionSegmentState()
            return self._state[ws_id]

    def _is_legitimate_polling(self, tool_name: str, args: dict[str, Any]) -> bool:
        """Check if this is a legitimate polling/background operation."""
        if tool_name in self._polling_tools:
            return True
        if tool_name == 'bash' and args.get('run_in_background') is True:
            return True
        if tool_name in self._batch_tools:
            return True
        return False

    def _is_alternating_cycle(self, signatures: deque, window: int) -> bool:
        """Detect short alternating repetition cycles (e.g., A,B,A,B)."""
        if len(signatures) < window:
            return False
        recent = list(signatures)[-window:]
        # Check for ABAB pattern
        if window >= 4 and recent[0] == recent[2] and recent[1] == recent[3] and recent[0] != recent[1]:
            return True
        # Check for ABBA pattern
        if window >= 4 and recent[0] == recent[3] and recent[1] == recent[2] and recent[0] != recent[1]:
            return True
        return False

    def check_pre_dispatch(
        self,
        ws_id: str,
        tool_name: str,
        command_or_args: str,
        args: dict[str, Any],
    ) -> tuple[bool, Optional[str]]:
        """Pre-dispatch enforcement: called during tool preparation.

        Returns (should_block, reason). If should_block, the tool preparation
        should return an error item that will be caught by the approval gate.
        """
        state = self._get_state(ws_id)

        # Already tripped - block everything including exempt tools
        if state.tripped:
            return True, state.trip_reason or 'execution circuit breaker tripped'

        # Skip breaker for legitimate polling/background operations
        if self._is_legitimate_polling(tool_name, args):
            return False, None

        # Budget checks
        if state.tool_call_count >= self.max_tool_calls_per_segment:
            return True, f'tool call budget exceeded ({self.max_tool_calls_per_segment} per segment)'
        if state.model_turn_count >= self.max_model_turns_per_segment:
            return True, f'model turn budget exceeded ({self.max_model_turns_per_segment} per segment)'

        return False, None

    def record_model_turn(self, ws_id: str) -> tuple[bool, Optional[str]]:
        """Record a model turn and check budget."""
        state = self._get_state(ws_id)
        state.model_turn_count += 1
        if state.model_turn_count > self.max_model_turns_per_segment:
            state.tripped = True
            state.trip_reason = f'model turn budget exceeded ({self.max_model_turns_per_segment} per segment)'
            return True, state.trip_reason
        return False, None

    def record_tool_result(
        self,
        ws_id: str,
        tool_name: str,
        command_or_args: str,
        stdout: str,
        stderr: str,
        rc: int,
    ) -> tuple[bool, Optional[str]]:
        """Post-result observation: called after tool execution.

        Returns (should_trip, reason). If should_trip, the breaker has tripped
        and subsequent pre-dispatch checks will block.
        """
        state = self._get_state(ws_id)

        # Skip for legitimate polling
        if self._is_legitimate_polling(tool_name, {}):
            return False, None

        state.tool_call_count += 1

        # Compute signatures
        error_text = stderr if rc != 0 else ''
        sig = compute_tool_signature(tool_name, command_or_args, error_text, rc)
        result_sig = compute_result_signature(tool_name, command_or_args, stdout, stderr, rc)

        state.recent_signatures.append(sig)

        # Check alternating cycle
        if self._is_alternating_cycle(state.recent_signatures, self.alternating_cycle_window):
            state.tripped = True
            state.trip_reason = f'alternating repetition cycle detected (window={self.alternating_cycle_window})'
            log.warning('execution_policy.alternating_cycle', ws_id=ws_id, signatures=list(state.recent_signatures))
            return True, state.trip_reason

        if rc != 0:
            # Error path: track equivalent consecutive errors
            if sig == state.last_error_signature:
                state.equivalent_errors[sig] = state.equivalent_errors.get(sig, 0) + 1
            else:
                state.equivalent_errors = {sig: 1}
                state.last_error_signature = sig

            if state.equivalent_errors[sig] >= self.max_equivalent_errors:
                state.tripped = True
                state.trip_reason = f'{self.max_equivalent_errors} equivalent consecutive errors (sig={sig})'
                log.warning('execution_policy.equivalent_errors', ws_id=ws_id, sig=sig, count=state.equivalent_errors[sig])
                return True, state.trip_reason

            # No-progress: same observable result (stdout+stderr) on failure
            state.no_progress_counts[sig] = state.no_progress_counts.get(sig, 0) + 1
            if state.no_progress_counts[sig] >= self.max_no_progress:
                state.tripped = True
                state.trip_reason = f'{self.max_no_progress} no-progress calls (sig={sig})'
                log.warning('execution_policy.no_progress', ws_id=ws_id, sig=sig, count=state.no_progress_counts[sig])
                return True, state.trip_reason
        else:
            # Success path: track unchanged successful results
            state.unchanged_success_counts[result_sig] = state.unchanged_success_counts.get(result_sig, 0) + 1
            if state.unchanged_success_counts[result_sig] >= self.same_result_success_limit:
                state.tripped = True
                state.trip_reason = f'{self.same_result_success_limit} unchanged successful results (sig={result_sig})'
                log.warning('execution_policy.unchanged_success', ws_id=ws_id, sig=result_sig, count=state.unchanged_success_counts[result_sig])
                return True, state.trip_reason

        # Budget check
        if state.tool_call_count >= self.max_tool_calls_per_segment:
            state.tripped = True
            state.trip_reason = f'tool call budget exceeded ({self.max_tool_calls_per_segment} per segment)'
            return True, state.trip_reason

        return False, None

    def reset_segment(self, ws_id: str) -> None:
        """Reset execution segment state (called at generation boundary)."""
        with self._lock:
            if ws_id in self._state:
                self._state[ws_id].reset_counters()

    def get_state_summary(self, ws_id: str) -> dict[str, Any]:
        """Get a summary of current breaker state for debugging/observability."""
        state = self._get_state(ws_id)
        return {
            'tool_call_count': state.tool_call_count,
            'model_turn_count': state.model_turn_count,
            'equivalent_errors': dict(state.equivalent_errors),
            'no_progress_counts': dict(state.no_progress_counts),
            'unchanged_success_counts': dict(state.unchanged_success_counts),
            'recent_signatures': list(state.recent_signatures),
            'tripped': state.tripped,
            'trip_reason': state.trip_reason,
        }


# Global instance attached to session
_global_policy: Optional[WorkstreamExecutionPolicy] = None


def get_execution_policy() -> WorkstreamExecutionPolicy:
    """Get or create the global execution policy instance."""
    global _global_policy
    if _global_policy is None:
        _global_policy = WorkstreamExecutionPolicy()
    return _global_policy


def reset_execution_policy() -> None:
    """Reset the global policy (for testing)."""
    global _global_policy
    _global_policy = None