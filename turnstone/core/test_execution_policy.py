#!/usr/bin/env python3
"""Standalone test suite for WorkstreamExecutionPolicy — replay captured incident and verify breaker behavior.
This version avoids turnstone imports by providing minimal mocks.
"""

from __future__ import annotations

import sys
import hashlib
import re
from collections import deque
from dataclasses import dataclass, field
from typing import Any, Optional
import threading


# --- Minimal mocks for turnstone dependencies ---

class MockLog:
    @staticmethod
    def warning(msg, **kwargs):
        pass
    
    @staticmethod
    def info(msg, **kwargs):
        pass

log = MockLog()

def get_logger(name):
    return log


# --- Copy the execution policy implementation with mocks ---

# Conservative test defaults (proposed configurable values, not production settings)
_DEFAULT_MAX_EQUIVALENT_ERRORS = 3
_DEFAULT_MAX_NO_PROGRESS = 5
_DEFAULT_MAX_TOOL_CALLS_PER_SEGMENT = 100
_DEFAULT_MAX_MODEL_TURNS_PER_SEGMENT = 50
_DEFAULT_ALTERNATING_CYCLE_WINDOW = 4  # e.g., A,B,A,B pattern
_DEFAULT_SAME_RESULT_SUCCESS_LIMIT = 5


# Regex to normalize transient paths and generated identifiers in command/error text
_TEMP_PATH_RE = re.compile(r'/tmp/[a-zA-Z0-9_.-]+')
_SCRIPT_PATH_RE = re.compile(r'/tmp/tmp[a-zA-Z0-9_]+[a-zA-Z0-9_.]*\.sh')
_UUID_RE = re.compile(r'[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}')
_HEX_RE = re.compile(r'\b[a-f0-9]{16,}\b')
# Match numbers 10+ that are standalone (not part of words/identifiers)
_NUMBER_RE = re.compile(r'(?<![a-zA-Z0-9_])\d{2,}(?![a-zA-Z0-9_])')
_BACKGROUND_SHELL_RE = re.compile(r'bash_\d+')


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
    # Replace background shell handles
    normalized = _BACKGROUND_SHELL_RE.sub('bash_N', normalized)
    # Replace UUIDs
    normalized = _UUID_RE.sub('UUID', normalized)
    # Replace long hex strings (sha256 etc.)
    normalized = _HEX_RE.sub('HEX', normalized)
    # Replace large numbers (counters) but preserve small ones (flags, ports)
    normalized = _NUMBER_RE.sub('NUM', normalized)
    return normalized.strip()


def normalize_error_for_comparison(error_text: str) -> str:
    """Normalize an error/stderr/stdout text for semantic equivalence comparison."""
    if not error_text:
        return ''
    normalized = error_text
    # Same normalizations as command plus temp paths in error output
    # Apply in order: script paths first (most specific), then generic temp paths
    # Use a placeholder that won't be re-matched by the generic temp path regex
    normalized = _SCRIPT_PATH_RE.sub('__TMP_SCRIPT__', normalized)
    normalized = _TEMP_PATH_RE.sub('/tmp/PATH', normalized)
    # Restore the script placeholder to its canonical form
    normalized = normalized.replace('__TMP_SCRIPT__', '/tmp/tmpSCRIPT.sh')
    normalized = _BACKGROUND_SHELL_RE.sub('bash_N', normalized)
    normalized = _UUID_RE.sub('UUID', normalized)
    normalized = _HEX_RE.sub('HEX', normalized)
    normalized = _NUMBER_RE.sub('NUM', normalized)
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
    """Compute a signature for a successful tool result to detect unchanged results.
    
    Normalizes the command/args but compares stdout/stderr as-is (with only
    whitespace normalization) to detect genuinely unchanged observable results.
    """
    norm_cmd = normalize_command_for_comparison(command_or_args)
    # Only normalize whitespace in output, preserve actual content differences
    norm_out = re.sub(r'\s+', ' ', stdout).strip()[:500] if stdout else ''
    norm_err = re.sub(r'\s+', ' ', stderr).strip()[:500] if stderr else ''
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
        
        # Skip breaker for legitimate polling/background operations
        if self._is_legitimate_polling(tool_name, args):
            return False, None
        
        # Budget checks - block if we've already reached the budget
        if state.tool_call_count >= self.max_tool_calls_per_segment:
            return True, f'tool call budget exceeded ({self.max_tool_calls_per_segment} per segment)'
        if state.model_turn_count >= self.max_model_turns_per_segment:
            return True, f'model turn budget exceeded ({self.max_model_turns_per_segment} per segment)'
        
        # Already tripped
        if state.tripped:
            return True, state.trip_reason or 'execution circuit breaker tripped'
        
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
            # log.warning('execution_policy.alternating_cycle', ws_id=ws_id, signatures=list(state.recent_signatures))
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
                # log.warning('execution_policy.equivalent_errors', ws_id=ws_id, sig=sig, count=state.equivalent_errors[sig])
                return True, state.trip_reason
            
            # No-progress: same observable result (stdout+stderr) on failure
            state.no_progress_counts[sig] = state.no_progress_counts.get(sig, 0) + 1
            if state.no_progress_counts[sig] >= self.max_no_progress:
                state.tripped = True
                state.trip_reason = f'{self.max_no_progress} no-progress calls (sig={sig})'
                # log.warning('execution_policy.no_progress', ws_id=ws_id, sig=sig, count=state.no_progress_counts[sig])
                return True, state.trip_reason
        else:
            # Success path: track unchanged successful results
            state.unchanged_success_counts[result_sig] = state.unchanged_success_counts.get(result_sig, 0) + 1
            if state.unchanged_success_counts[result_sig] >= self.same_result_success_limit:
                state.tripped = True
                state.trip_reason = f'{self.same_result_success_limit} unchanged successful results (sig={result_sig})'
                # log.warning('execution_policy.unchanged_success', ws_id=ws_id, sig=result_sig, count=state.unchanged_success_counts[result_sig])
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


# Global instance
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


# --- Tests ---

def test_normalize_command():
    """Test command normalization preserves genuine differences, collapses incidental changes."""
    # Echo tests with incrementing numbers
    cmd1 = 'echo "host_exec echo test 29"'
    cmd2 = 'echo "host_exec echo test 30"'
    cmd3 = 'echo "host_exec echo test 138"'
    
    norm1 = normalize_command_for_comparison(cmd1)
    norm2 = normalize_command_for_comparison(cmd2)
    norm3 = normalize_command_for_comparison(cmd3)
    
    # All should normalize to the same form (NUM replaces the incrementing number)
    assert norm1 == norm2 == norm3 == 'echo "host_exec echo test NUM"', f'{norm1} != {norm2} != {norm3}'
    print('✓ Incrementing echo tests normalize identically')
    
    # Different commands should stay different
    cmd_diff = 'echo "different command"'
    assert normalize_command_for_comparison(cmd_diff) != norm1
    print('✓ Genuinely different commands remain different')
    
    # Temp script paths
    script1 = '/tmp/tmpabc123.sh'
    script2 = '/tmp/tmpxyz789.sh'
    assert normalize_command_for_comparison(script1) == normalize_command_for_comparison(script2) == '/tmp/tmpSCRIPT.sh'
    print('✓ Temp script paths normalize identically')
    
    # Background shell handles
    bash1 = 'bash_output(id="bash_123")'
    bash2 = 'bash_output(id="bash_456")'
    assert normalize_command_for_comparison(bash1) == normalize_command_for_comparison(bash2) == 'bash_output(id="bash_N")'
    print('✓ Background shell handles normalize identically')


def test_normalize_error():
    """Test error normalization."""
    err1 = '/tmp/tmpabc123.sh: line 2: unexpected EOF while looking for matching'
    err2 = '/tmp/tmpxyz789.sh: line 2: unexpected EOF while looking for matching'
    
    norm1 = normalize_error_for_comparison(err1)
    norm2 = normalize_error_for_comparison(err2)
    
    assert norm1 == norm2
    assert '/tmp/tmpSCRIPT.sh' in norm1
    print('✓ Errors with different temp paths normalize identically')


def test_compute_signatures():
    """Test signature computation for equivalent detection."""
    # Same tool, normalized command, same error, same rc -> same signature
    sig1 = compute_tool_signature('bash', 'echo "test NUM"', 'syntax error', 2)
    sig2 = compute_tool_signature('bash', 'echo "test NUM"', 'syntax error', 2)
    assert sig1 == sig2
    print('✓ Identical executions produce identical signatures')
    
    # Different rc -> different signature
    sig3 = compute_tool_signature('bash', 'echo "test NUM"', 'syntax error', 1)
    assert sig1 != sig3
    print('✓ Different exit codes produce different signatures')
    
    # Result signature for success
    rsig1 = compute_result_signature('bash', 'echo "test"', 'output', '', 0)
    rsig2 = compute_result_signature('bash', 'echo "test"', 'output', '', 0)
    assert rsig1 == rsig2
    print('✓ Identical successful results produce identical signatures')


def test_incident_replay():
    """Replay the captured incident: 138 echo tests, 28 succeeded, 110 failed with equivalent syntax errors."""
    reset_execution_policy()
    policy = WorkstreamExecutionPolicy(
        max_equivalent_errors=3,
        max_no_progress=5,
        max_tool_calls_per_segment=100,
        max_model_turns_per_segment=50,
    )
    ws_id = 'test-incident-replay'
    
    # Simulate the 138 echo tests
    # Tests 1-28: successful (rc=0)
    # Tests 29-138: failed with equivalent syntax errors (rc=2)
    
    success_count = 0
    error_count = 0
    tripped = False
    
    for i in range(1, 139):
        # Pre-dispatch check
        blocked, reason = policy.check_pre_dispatch(ws_id, 'bash', f'echo "host_exec echo test {i}"', {})
        if blocked:
            tripped = True
            print(f'  Blocked at test {i}: {reason}')
            break
        
        # Record model turn (every few tests)
        if i % 5 == 0:
            policy.record_model_turn(ws_id)
        
        if i <= 28:
            # Successful tests
            rc = 0
            stdout = f'host_exec echo test {i}\n'
            stderr = ''
        else:
            # Failed tests with equivalent syntax errors
            rc = 2
            stdout = ''
            # Each test has a different temp script name in the error
            stderr = f'/tmp/tmp{i}abc.sh: line 2: unexpected EOF while looking for matching'
        
        # Post-result observation
        should_trip, reason = policy.record_tool_result(
            ws_id, 'bash', f'echo "host_exec echo test {i}"', stdout, stderr, rc
        )
        
        if rc == 0:
            success_count += 1
        else:
            error_count += 1
            
        if should_trip:
            tripped = True
            print(f'  Breaker tripped at test {i}: {reason}')
            break
    
    print(f'  Total: {success_count} succeeded, {error_count} failed, tripped={tripped}')
    
    # The breaker SHOULD trip on the malformed echo loop (tests 29+)
    # Within 3 equivalent errors (max_equivalent_errors=3)
    assert tripped, 'Breaker should have tripped on equivalent errors'
    assert error_count >= 3, f'Should have seen at least 3 errors before trip, got {error_count}'
    summary = policy.get_state_summary(ws_id)
    assert 'equivalent consecutive errors' in summary['trip_reason'] or \
           'no-progress' in summary['trip_reason'], f"Wrong trip reason: {summary['trip_reason']}"
    print('✓ Malformed echo loop correctly interrupted')
    
    return True


def test_successful_loop_not_interrupted():
    """Test that a successful repeated command with changing output is NOT interrupted."""
    reset_execution_policy()
    policy = WorkstreamExecutionPolicy(
        max_equivalent_errors=3,
        max_no_progress=5,
        max_tool_calls_per_segment=100,
        max_model_turns_per_segment=50,
        same_result_success_limit=5,
    )
    ws_id = 'test-successful-loop'
    
    # Simulate a successful loop that produces different output each time
    # e.g., `sleep 1; echo tick-{counter}`
    tripped = False
    for i in range(1, 20):
        blocked, reason = policy.check_pre_dispatch(ws_id, 'bash', f'sleep 1; echo tick-{i}', {})
        if blocked:
            tripped = True
            break
        
        # Each iteration has different output
        stdout = f'tick-{i}\n'
        stderr = ''
        should_trip, reason = policy.record_tool_result(
            ws_id, 'bash', f'sleep 1; echo tick-{i}', stdout, stderr, 0
        )
        if should_trip:
            tripped = True
            print(f'  Unexpectedly tripped at iteration {i}: {reason}')
            break
    
    assert not tripped, 'Successful loop with changing output should NOT be interrupted'
    print('✓ Successful loop with changing output not interrupted')


def test_unchanged_success_limit():
    """Test that repeated successful operations with UNCHANGED observable results are limited."""
    reset_execution_policy()
    policy = WorkstreamExecutionPolicy(
        same_result_success_limit=3,
    )
    ws_id = 'test-unchanged-success'
    
    tripped = False
    for i in range(1, 10):
        blocked, _ = policy.check_pre_dispatch(ws_id, 'bash', 'echo "same output"', {})
        if blocked:
            tripped = True
            break
        
        # SAME output every time
        stdout = 'same output\n'
        stderr = ''
        should_trip, reason = policy.record_tool_result(
            ws_id, 'bash', 'echo "same output"', stdout, stderr, 0
        )
        if should_trip:
            tripped = True
            print(f'  Correctly tripped at iteration {i}: {reason}')
            break
    
    assert tripped, 'Should trip on repeated unchanged successful results'
    print('✓ Repeated unchanged successful results correctly limited')


def test_alternating_cycle():
    """Test detection of alternating repetition cycles (A,B,A,B)."""
    reset_execution_policy()
    policy = WorkstreamExecutionPolicy(
        alternating_cycle_window=4,
    )
    ws_id = 'test-alternating'
    
    # Simulate A,B,A,B pattern
    commands = ['echo A', 'echo B', 'echo A', 'echo B']
    tripped = False
    
    for i, cmd in enumerate(commands):
        blocked, _ = policy.check_pre_dispatch(ws_id, 'bash', cmd, {})
        if blocked:
            tripped = True
            break
        
        stdout = f'{cmd.split()[-1]}\n'
        should_trip, reason = policy.record_tool_result(ws_id, 'bash', cmd, stdout, '', 0)
        if should_trip:
            tripped = True
            print(f'  Correctly tripped at step {i+1}: {reason}')
            break
    
    assert tripped, 'Should detect alternating A,B,A,B cycle'
    print('✓ Alternating repetition cycle correctly detected')


def test_legitimate_polling_exempt():
    """Test that legitimate polling/background operations are exempt."""
    reset_execution_policy()
    policy = WorkstreamExecutionPolicy(
        max_equivalent_errors=2,
        max_no_progress=2,
    )
    ws_id = 'test-polling-exempt'
    
    # bash_output (polling) should be exempt
    for i in range(10):
        blocked, _ = policy.check_pre_dispatch(ws_id, 'bash_output', 'read output', {'shell_id': 'bash_1'})
        assert not blocked, f'bash_output should be exempt, but blocked at {i}'
        
        # Even with errors, should not trip
        should_trip, _ = policy.record_tool_result(
            ws_id, 'bash_output', 'read output', '', 'some error', 1
        )
        assert not should_trip, 'bash_output should be exempt from breaker'
    
    # run_in_background=True should be exempt
    for i in range(10):
        blocked, _ = policy.check_pre_dispatch(ws_id, 'bash', 'server &', {'run_in_background': True})
        assert not blocked, f'background bash should be exempt, but blocked at {i}'
    
    print('✓ Legitimate polling/background operations exempt')


def test_budget_limits():
    """Test tool call and model turn budget enforcement."""
    reset_execution_policy()
    policy = WorkstreamExecutionPolicy(
        max_tool_calls_per_segment=5,
        max_model_turns_per_segment=3,
    )
    ws_id = 'test-budget'
    
    # Tool call budget - simulate full dispatch cycle with result recording
    for i in range(6):
        blocked, reason = policy.check_pre_dispatch(ws_id, 'bash', f'echo {i}', {})
        if i < 5:
            assert not blocked, f'Should not block before budget: {reason}'
            # Record result after successful dispatch
            policy.record_tool_result(ws_id, 'bash', f'echo {i}', f'echo {i}\n', '', 0)
        else:
            assert blocked, 'Should block when tool call budget exceeded'
            assert 'tool call budget exceeded' in reason
    
    reset_execution_policy()
    policy = WorkstreamExecutionPolicy(max_model_turns_per_segment=2)
    
    # Model turn budget
    for i in range(3):
        should_trip, reason = policy.record_model_turn(ws_id)
        if i < 2:
            assert not should_trip, f'Should not trip before budget: {reason}'
        else:
            assert should_trip, 'Should trip when model turn budget exceeded'
            assert 'model turn budget exceeded' in reason
    
    print('✓ Budget limits correctly enforced')


def test_segment_reset():
    """Test that segment reset clears state (survives compaction boundary)."""
    reset_execution_policy()
    policy = WorkstreamExecutionPolicy(max_equivalent_errors=2)
    ws_id = 'test-reset'
    
    # Trigger some errors
    for i in range(3):
        policy.record_tool_result(ws_id, 'bash', 'bad cmd', '', 'error', 1)
    
    assert policy.get_state_summary(ws_id)['tripped']
    
    # Reset segment (e.g., at generation boundary / compaction)
    policy.reset_segment(ws_id)
    
    assert not policy.get_state_summary(ws_id)['tripped']
    assert policy.get_state_summary(ws_id)['tool_call_count'] == 0
    print('✓ Segment reset correctly clears state')


def run_all_tests():
    """Run all tests and report results."""
    print('=' * 60)
    print('Execution Policy Test Suite (Standalone)')
    print('=' * 60)
    
    tests = [
        ('normalize_command', test_normalize_command),
        ('normalize_error', test_normalize_error),
        ('compute_signatures', test_compute_signatures),
        ('incident_replay', test_incident_replay),
        ('successful_loop_not_interrupted', test_successful_loop_not_interrupted),
        ('unchanged_success_limit', test_unchanged_success_limit),
        ('alternating_cycle', test_alternating_cycle),
        ('legitimate_polling_exempt', test_legitimate_polling_exempt),
        ('budget_limits', test_budget_limits),
        ('segment_reset', test_segment_reset),
    ]
    
    passed = 0
    failed = 0
    
    for name, test_fn in tests:
        try:
            print(f'\n--- {name} ---')
            test_fn()
            passed += 1
        except Exception as e:
            print(f'FAILED: {name}: {e}')
            import traceback
            traceback.print_exc()
            failed += 1
    
    print('\n' + '=' * 60)
    print(f'Results: {passed} passed, {failed} failed')
    print('=' * 60)
    
    return failed == 0


if __name__ == '__main__':
    success = run_all_tests()
    sys.exit(0 if success else 1)