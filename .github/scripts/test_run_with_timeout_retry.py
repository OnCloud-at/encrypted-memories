"""Tests for run_with_timeout_retry.py: one retry for an attempt that reached its limit, none for any other end."""
import os
import signal
import subprocess
import sys
import tempfile
import unittest
from contextlib import ExitStack, redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import Mock, patch

import run_with_timeout_retry as retry

SCRIPT = Path(__file__).resolve().parent / "run_with_timeout_retry.py"
LIMIT = "60"


def run(*command):
    return subprocess.run([sys.executable, str(SCRIPT), *command], capture_output=True, text=True, timeout=60)


@patch.dict(os.environ, GITHUB_STEP_SUMMARY="", IOS_TEST_RESULT_BUNDLE_PATH="")
class RunWithTimeoutRetryTests(unittest.TestCase):
    def test_a_command_that_ends_by_itself_keeps_its_exit_status_and_runs_once(self):
        with tempfile.TemporaryDirectory() as directory:
            count = Path(directory) / "count"
            for status in (0, 3, 124):
                count.write_text("")
                done = run(LIMIT, "bash", "-c", f"echo x >> {count}; exit {status}")
                self.assertEqual(status, done.returncode)
                self.assertEqual(1, len(count.read_text().split()), "a failed test is never run again by this script")

    def test_an_attempt_that_hangs_preserves_the_bundle_and_runs_once_more(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / "tests.xcresult"
            bundle.mkdir()
            output = StringIO()
            with patch.dict(os.environ, {"IOS_TEST_RESULT_BUNDLE_PATH": str(bundle)}), redirect_stdout(output), \
                    patch.object(retry, "run_attempt", side_effect=[None, 0]):
                self.assertEqual(0, retry.main(["runner", "60", "test"]))
            self.assertTrue((Path(directory) / "tests-attempt1.xcresult").exists())
            self.assertFalse(bundle.exists())
            self.assertIn("Attempt 1 reached its time limit", output.getvalue())
            self.assertIn("::warning title=A hosted run reached its step limit::", output.getvalue())

    def test_a_second_hang_ends_with_status_124_and_a_third_run_never_starts(self):
        output = StringIO()
        with redirect_stdout(output), patch.object(retry, "run_attempt", side_effect=[None, None, 0]):
            self.assertEqual(124, retry.main(["runner", "60", "test"]))
        self.assertIn("Attempt 2 also reached the time limit", output.getvalue())

    def test_a_child_that_ignores_term_does_not_survive_the_leader(self):
        # The child signals readiness after it ignores TERM. Its input pipe keeps it alive until KILL.
        command = ["bash", "-c", 'exec 3<&0; (trap "" TERM; echo ready; read -r line <&3 && echo survived) & wait']
        launch = subprocess.Popen
        child = None

        def start(*args, **kwargs):
            nonlocal child
            child = stack.enter_context(launch(*args, **kwargs, stdin=subprocess.PIPE, stdout=subprocess.PIPE))
            self.assertEqual(child.stdout.readline(), b"ready\n")
            return child

        with ExitStack() as stack, patch.object(subprocess, "Popen", side_effect=start):
            self.assertIsNone(retry.run_attempt(command, 0))
            output, _ = child.communicate(b"probe\n")
        self.assertEqual(output, b"", "a child of the timed out command survived KILL")

    def test_macos_must_confirm_that_the_group_disappeared_after_permission_denied(self):
        # Darwin can report EPERM while the last child exits. A live or inaccessible group blocks a retry.
        for platform, leader, probes, gone in (
            ("darwin", -15, [PermissionError, ProcessLookupError], True),
            ("darwin", None, [ProcessLookupError], False),
            ("darwin", -15, [None], False),
            ("darwin", -15, [PermissionError] * 10, False),
            ("linux", -15, [ProcessLookupError], False),
        ):
            process = Mock(pid=123)
            process.wait.side_effect = [subprocess.TimeoutExpired("test", 60), leader, leader]
            process.poll.return_value = leader
            check = Mock(side_effect=probes)

            def signal_group(pid, signum):
                if signum == signal.SIGKILL:
                    raise PermissionError
                if signum == 0:
                    return check()

            with self.subTest(platform=platform, leader=leader, probes=probes), patch.object(sys, "platform", platform), \
                    patch.object(subprocess, "Popen", return_value=process), patch("time.sleep"), \
                    patch.object(os, "killpg", side_effect=signal_group):
                if gone:
                    self.assertIsNone(retry.run_attempt(["test"], 60))
                else:
                    with self.assertRaises(PermissionError):
                        retry.run_attempt(["test"], 60)

    def test_a_wrong_call_is_a_usage_error(self):
        self.assertEqual(64, run("0", "true").returncode)
        self.assertEqual(64, run("abc", "true").returncode)
        self.assertEqual(64, run(LIMIT).returncode)


if __name__ == "__main__":
    unittest.main()
