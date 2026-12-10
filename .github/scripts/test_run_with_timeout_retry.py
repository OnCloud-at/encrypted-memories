"""Tests for run_with_timeout_retry.py: one retry for an attempt that reached its limit, none for any other end."""
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "run_with_timeout_retry.py"
LIMIT = "0.03"  # minutes: 1.8 seconds


def run(*command, env=None):
    return subprocess.run([sys.executable, str(SCRIPT), *command], capture_output=True, text=True,
                          env={**os.environ, **(env or {})}, timeout=60)


class RunWithTimeoutRetryTests(unittest.TestCase):
    def test_a_command_that_ends_by_itself_keeps_its_exit_status_and_runs_once(self):
        with tempfile.TemporaryDirectory() as directory:
            count = Path(directory) / "count"
            for status in (0, 3):
                count.write_text("")
                done = run(LIMIT, "bash", "-c", f"echo x >> {count}; exit {status}")
                self.assertEqual(status, done.returncode)
                self.assertEqual(1, len(count.read_text().split()), "a failed test is never run again by this script")

    def test_an_attempt_that_hangs_is_ended_and_the_command_runs_once_more(self):
        with tempfile.TemporaryDirectory() as directory:
            count = Path(directory) / "count"
            # The first call hangs; the second ends at once. The counter file tells them apart.
            script = f'echo x >> {count}; if [[ $(wc -l < {count}) -eq 1 ]]; then sleep 60; fi; exit 0'
            done = run(LIMIT, "bash", "-c", script)
            self.assertEqual(0, done.returncode, done.stderr)
            self.assertEqual(2, len(count.read_text().split()))
            self.assertIn("Attempt 1 reached its time limit", done.stdout)
            self.assertIn("::warning title=A hosted run reached its step limit::", done.stdout)

    def test_a_second_hang_ends_with_status_124_and_a_third_run_never_starts(self):
        with tempfile.TemporaryDirectory() as directory:
            count = Path(directory) / "count"
            done = run(LIMIT, "bash", "-c", f"echo x >> {count}; sleep 60")
            self.assertEqual(124, done.returncode)
            self.assertEqual(2, len(count.read_text().split()))
            self.assertIn("Attempt 2 also reached the time limit", done.stdout)

    def test_the_whole_process_group_ends_and_the_result_bundle_moves_aside(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / "tests.xcresult"
            bundle.mkdir()  # the bundle exists before the first attempt, so the test does not depend on how fast it starts
            started = Path(directory) / "started"
            child_marker = Path(directory) / "child-survived"
            # The command starts a child that would write a marker after 6 seconds; the group kill must stop it.
            script = f"touch {started}; (sleep 6; touch {child_marker}) & sleep 60"
            run("0.05", "bash", "-c", script, env={"IOS_TEST_RESULT_BUNDLE_PATH": str(bundle)})
            self.assertTrue(started.exists(), "the command did not start within the limit of the test; the machine is overloaded")
            self.assertTrue((Path(directory) / "tests-attempt1.xcresult").exists())
            time.sleep(7)
            self.assertFalse(child_marker.exists(), "the child of a hung attempt outlived the kill")

    def test_a_wrong_call_is_a_usage_error(self):
        self.assertEqual(64, run("0", "true").returncode)
        self.assertEqual(64, run("abc", "true").returncode)
        self.assertEqual(64, run(LIMIT).returncode)


if __name__ == "__main__":
    unittest.main()
