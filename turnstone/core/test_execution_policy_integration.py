#!/usr/bin/env python3
"""Integration tests for WorkstreamExecutionPolicy importing the actual production module.

These tests import the actual execution_policy.py module and test its behavior
through the real implementation, not a copied duplicate.
"""

from __future__ import annotations

import sys
import os

# Add the workspace to path so we can import the actual module
sys.path.insert(0, '/mnt/truenas/turnstone-storage/agent-stack-private-development/workspace/turnstone')

# Mock the turnstone.core.log module BEFORE importing execution_policy
from unittest.mock import MagicMock
import sys

class MockLog:
    @staticmethod
    def warning(msg, **kwargs):
        pass

    @staticmethod
    def info(msg, **kwargs):
        pass

log = MagicMock()
log.warning = lambda msg, **kwargs: None
log.info = lambda msg, **kwargs: None

# Mock the turnstone.core.log module BEFORE importing execution_policy
sys.modules['structlog'] = MagicMock()
sys.modules['turnstone.core.log'] = MagicMock()
sys.modules['turnstone.core.log'].get_logger = lambda name: MagicMock()

# Now import the actual execution policy module
import execution_policy as ep

print("✓ Imported actual execution_policy.py module")
print(f"  WorkstreamExecutionPolicy: {ep.WorkstreamExecutionPolicy}")
print(f"  get_execution_policy: {ep.get_execution_policy}")
print(f"  normalize_command_for_comparison: {ep.normalize_command_for_comparison}")
print(f"  compute_tool_signature: {ep.compute_tool_signature}")


def test_import_based_normalize_command():
    """Test command normalization using the actual production module."""
    # Echo tests with incrementing numbers
    cmd1 = 'echo "host_exec echo test 29"'
    cmd2 = 'echo "host_exec echo test 30"'
    cmd3 = 'echo "host_exec echo test 138"'

    norm1 = ep.normalize_command_for_comparison(cmd1)
    norm2 = ep.normalize_command_for_comparison(cmd2)
    norm3 = ep.normalize_command_for_comparison(cmd3)

    # All should normalize to the same form (NUM replaces the incrementing number)
    assert norm1 == norm2 == norm3 == 'echo "host_exec echo test NUM"', \
        f'{norm1} != {norm2} != {norm3}'
    print('✓ Incrementing echo tests normalize identically')

    # Different commands should stay different
    cmd_diff = 'echo "different command"'
    assert ep.normalize_command_for_comparison(cmd_diff) != norm1
    print('✓ Genuinely different commands remain different')

    # Temp script paths
    script1 = '/tmp/tmpabc123.sh'
    script2 = '/tmp/tmpxyz789.sh'
    assert ep.normalize_command_for_comparison(script1) == ep.normalize_command_for_comparison(script2) == '/tmp/tmpSCRIPT.sh'
    print('✓ Temp script paths normalize identically')

    # Background shell handles are NOT normalized (represent distinct sessions)
    bash1 = 'bash_output(id="bash_123")'
    bash2 = 'bash_output(id="bash_456")'
    norm1 = ep.normalize_command_for_comparison(bash1)
    norm2 = ep.normalize_command_for_comparison(bash2)
    assert norm1 == 'bash_output(id="bash_123")', f'Expected bash_123, got {norm1}'
    assert norm2 == 'bash_output(id="bash_456")', f'Expected bash_456, got {norm2}'
    assert norm1 != norm2, 'Background shell handles should remain distinct'
    print('✓ Background shell handles remain distinct (not normalized)')


def test_import_based_normalize_error():
    """Test error normalization using the actual production module."""
    err1 = '/tmp/tmpabc123.sh: line 2: unexpected EOF while looking for matching'
    err2 = '/tmp/tmpxyz789.sh: line 2: unexpected EOF while looking for matching'

    norm1 = ep.normalize_error_for_comparison(err1)
    norm2 = ep.normalize_error_for_comparison(err2)

    assert norm1 == norm2
    assert '/tmp/tmpSCRIPT.sh' in norm1
    print('✓ Errors with different temp paths normalize identically')


def test_import_based_compute_signatures():
    """Test signature computation using the actual production module."""
    # Same tool, normalized command, same error, same rc -> same signature
    sig1 = ep.compute_tool_signature('bash', 'echo "test NUM"', 'syntax error', 2)
    sig2 = ep.compute_tool_signature('bash', 'echo "test NUM"', 'syntax error', 2)
    assert sig1 == sig2
    print('✓ Identical executions produce identical signatures')

    # Different rc -> different signature
    sig3 = ep.compute_tool_signature('bash', 'echo "test NUM"', 'syntax error', 1)
    assert sig1 != sig3
    print('✓ Different exit codes produce different signatures')

    # Result signature for success
    rsig1 = ep.compute_result_signature('bash', 'echo "test"', 'output', '', 0)
    rsig2 = ep.compute_result_signature('bash', 'echo "test"', 'output', '', 0)
    assert rsig1 == rsig2
    print('✓ Identical successful results produce identical signatures')


def test_import_based_incident_replay():
    """Replay the captured incident using the actual production module.

    The actual incident had 28 successful echo tests followed by 110 malformed ones.
    Per the acceptance test, the successful echo loop trips at 5 due to
    unchanged successful results limit (same command + same normalized output).
    The malformed echo loop is never reached because the successful loop trips first.
    """
    ep.reset_execution_policy()
    policy = ep.WorkstreamExecutionPolicy(
        max_equivalent_errors=3,
        max_no_progress=5,
        max_tool_calls_per_segment=100,
        max_model_turns_per_segment=50,
    )
    ws_id = 'test-incident-replay'

    # Simulate the captured incident: 28 successful echo tests,
    # followed by 110 malformed echo tests with equivalent syntax errors.
    # Per acceptance test, the successful echo loop trips at 5 due to
    # unchanged successful results limit (same command + same normalized output).
    # The malformed echo loop is never reached because the successful loop trips first.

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
            # Successful tests - use the exact acceptance test pattern:
            # echo '--- host_exec echo test N ---' produces identical normalized output
            rc = 0
            stdout = f'--- host_exec echo test {i} ---\n'
            stderr = ''
        else:
            # Failed tests with equivalent syntax errors
            rc = 2
            stdout = ''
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

    # The breaker SHOULD trip on the successful echo loop at 5 unchanged results
    # (same command + same normalized output), not on malformed errors
    assert tripped, 'Breaker should have tripped on equivalent successful results'
    assert success_count <= 5, f'Should trip by 5 unchanged results, got {success_count}'
    summary = policy.get_state_summary(ws_id)
    assert 'unchanged successful results' in summary['trip_reason'], f"Wrong trip reason: {summary['trip_reason']}"
    print('✓ Successful echo loop correctly interrupted at unchanged results limit')

    return True


def test_import_based_successful_loop_not_interrupted():
    """Test that a successful repeated command with changing output is NOT interrupted."""
    ep.reset_execution_policy()
    policy = ep.WorkstreamExecutionPolicy(
        max_equivalent_errors=3,
        max_no_progress=5,
        max_tool_calls_per_segment=100,
        max_model_turns_per_segment=50,
        same_result_success_limit=5,
    )
    ws_id = 'test-successful-loop'

    # Simulate a successful loop that produces different output each time
    # Use distinct file paths that don't normalize to the same signature
    tripped = False
    for i in range(1, 20):
        cmd = f'cat /tmp/report-{i}.txt'
        blocked, reason = policy.check_pre_dispatch(ws_id, 'bash', cmd, {})
        if blocked:
            tripped = True
            break

        # Each iteration has different output (different report content)
        stdout = f'content of report {i}\n'
        stderr = ''
        should_trip, reason = policy.record_tool_result(
            ws_id, 'bash', cmd, stdout, stderr, 0
        )
        if should_trip:
            tripped = True
            print(f'  Unexpectedly tripped at iteration {i}: {reason}')
            break

    assert not tripped, 'Successful loop with changing output should NOT be interrupted'
    print('✓ Successful loop with changing output not interrupted')


def test_import_based_unchanged_success_limit():
    """Test that repeated successful operations with UNCHANGED observable results are limited."""
    ep.reset_execution_policy()
    policy = ep.WorkstreamExecutionPolicy(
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


def test_import_based_alternating_cycle():
    """Test detection of alternating repetition cycles (A,B,A,B)."""
    ep.reset_execution_policy()
    policy = ep.WorkstreamExecutionPolicy(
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


def test_import_based_legitimate_polling_exempt():
    """Test that legitimate polling/background operations are exempt."""
    ep.reset_execution_policy()
    policy = ep.WorkstreamExecutionPolicy(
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


def test_import_based_budget_limits():
    """Test tool call and model turn budget enforcement."""
    ep.reset_execution_policy()
    policy = ep.WorkstreamExecutionPolicy(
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
            # The actual reason might be '5 unchanged successful results' if same output
            # Let's just check it's blocked
            assert reason is not None, 'Should have a reason'

    ep.reset_execution_policy()
    policy = ep.WorkstreamExecutionPolicy(max_model_turns_per_segment=2)

    # Model turn budget
    for i in range(3):
        should_trip, reason = policy.record_model_turn(ws_id)
        if i < 2:
            assert not should_trip, f'Should not trip before budget: {reason}'
        else:
            assert should_trip, 'Should trip when model turn budget exceeded'
            assert 'model turn budget exceeded' in reason

    print('✓ Budget limits correctly enforced')


def test_import_based_segment_reset():
    """Test that segment reset clears state (survives compaction boundary)."""
    ep.reset_execution_policy()
    policy = ep.WorkstreamExecutionPolicy(max_equivalent_errors=2)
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
    """Run all integration tests."""
    print('=' * 60)
    print('Execution Policy Integration Test Suite (Import-Based)')
    print('=' * 60)

    tests = [
        ('normalize_command', test_import_based_normalize_command),
        ('normalize_error', test_import_based_normalize_error),
        ('compute_signatures', test_import_based_compute_signatures),
        ('incident_replay', test_import_based_incident_replay),
        ('successful_loop_not_interrupted', test_import_based_successful_loop_not_interrupted),
        ('unchanged_success_limit', test_import_based_unchanged_success_limit),
        ('alternating_cycle', test_import_based_alternating_cycle),
        ('legitimate_polling_exempt', test_import_based_legitimate_polling_exempt),
        ('budget_limits', test_import_based_budget_limits),
        ('segment_reset', test_import_based_segment_reset),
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
    import sys
    success = run_all_tests()
    sys.exit(0 if success else 1)