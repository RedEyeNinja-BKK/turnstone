"""Independent #123 policy acceptance tests; run with Python 3.13/3.14.

Run: python workspace/turnstone/turnstone/core/review_execution_policy_acceptance.py -v
No production session, provider, network, shell execution, or copied policy.
These are intentionally red on the reviewed baseline; native-loop tests are separate.
"""
from __future__ import annotations

import importlib.util
import sys
import types
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

# Load exactly the adjacent source under test, not an installed or cached copy.
SOURCE = Path(__file__).resolve().with_name("execution_policy.py")
NAME = "_reviewed_execution_policy"
spec = importlib.util.spec_from_file_location(NAME, SOURCE)
assert spec is not None and spec.loader is not None
ep = importlib.util.module_from_spec(spec)
log_module = types.ModuleType("turnstone.core.log")
log_module.get_logger = Mock(return_value=Mock())
with patch.dict(sys.modules, {NAME: ep, "turnstone.core.log": log_module}):
    spec.loader.exec_module(ep)
assert Path(ep.__file__).resolve() == SOURCE


def echo_attempt(i: int, malformed: bool = False) -> tuple[str, str, str, int]:
    """Literal, sanitized transcript fixture: the malformed quote stays missing."""
    output = f"--- host_exec echo test {i} ---"
    cmd = f"echo '{output}"
    if malformed:
        error = f"/tmp/tmp{i}abc.sh: line 2: unexpected EOF while looking for matching `''"
        return cmd, "", error, 2
    return cmd + "'", output + "\n", "", 0


class PolicyAcceptance(unittest.TestCase):
    def replay(self, start: int, end: int, malformed: bool = False):
        policy = ep.WorkstreamExecutionPolicy()
        ws = "review"
        count = 0
        reason = None
        for i in range(start, end + 1):
            cmd, stdout, stderr, rc = echo_attempt(i, malformed)
            blocked, reason = policy.check_pre_dispatch(ws, "bash", cmd, {"command": cmd})
            if blocked:
                break
            count += 1
            tripped, reason = policy.record_tool_result(ws, "bash", cmd, stdout, stderr, rc)
            if tripped:
                break
        return policy, count, reason

    def test_successful_counter_only_echo_stops_by_five(self):
        policy, count, reason = self.replay(1, 28)
        print(f"successful fixture: observed={count}, reason={reason!r}")
        self.assertTrue(policy.get_state_summary("review")["tripped"])
        self.assertLessEqual(count, 5, f"executed {count} successful no-progress attempts")
        blocked, _ = policy.check_pre_dispatch("review", "bash", "echo 'next'", {})
        self.assertTrue(blocked)

    def test_malformed_echo_stops_by_three(self):
        policy, count, reason = self.replay(29, 138, malformed=True)
        print(f"malformed fixture: observed={count}, reason={reason!r}")
        self.assertTrue(policy.get_state_summary("review")["tripped"])
        self.assertLessEqual(count, 3, f"executed {count} equivalent malformed attempts")
        self.assertIn("error", reason or "")
        blocked, _ = policy.check_pre_dispatch("review", "bash", "echo 'next'", {})
        self.assertTrue(blocked)

    def test_distinct_operational_arguments_are_not_equivalent(self):
        cases = [
            ("curl http://localhost:8080", "curl http://localhost:9090"),
            ("cat /tmp/report-a", "cat /tmp/report-b"),
            ("read_file limit=100", "read_file limit=200"),
            ('{"shell_id":"bash_123"}', '{"shell_id":"bash_456"}'),
            ("git show " + "a" * 40, "git show " + "b" * 40),
            ('{"id":"11111111-1111-1111-1111-111111111111"}',
             '{"id":"22222222-2222-2222-2222-222222222222"}'),
        ]
        for a, b in cases:
            with self.subTest(a=a, b=b):
                self.assertNotEqual(
                    ep.normalize_command_for_comparison(a),
                    ep.normalize_command_for_comparison(b),
                )

    def test_distinct_files_can_be_processed_despite_same_output(self):
        policy = ep.WorkstreamExecutionPolicy()
        for i in range(1, 11):
            cmd = f"cat /tmp/report-{i}"
            blocked, reason = policy.check_pre_dispatch("files", "bash", cmd, {})
            self.assertFalse(blocked, reason)
            tripped, reason = policy.record_tool_result("files", "bash", cmd, "same\n", "", 0)
            self.assertFalse(tripped, reason)

    def test_tripped_policy_does_not_admit_more_exempt_tools(self):
        policy = ep.WorkstreamExecutionPolicy(max_equivalent_errors=3)
        for _ in range(3):
            policy.record_tool_result("trip", "bash", "bad cmd", "", "error", 2)
        self.assertTrue(policy.get_state_summary("trip")["tripped"])
        for name, args in [
            ("bash_output", {"shell_id": "bash_123"}),
            ("watch", {}),
            ("recall", {}),
            ("bash", {"command": "echo test", "run_in_background": True}),
            ("task_agent", {}),
            ("spawn_batch", {}),
        ]:
            with self.subTest(tool=name):
                blocked, _ = policy.check_pre_dispatch("trip", name, str(args), args)
                self.assertTrue(blocked, f"{name} bypassed a tripped segment")


if __name__ == "__main__":
    unittest.main()
