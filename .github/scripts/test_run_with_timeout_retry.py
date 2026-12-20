"""Tests for run_with_timeout_retry.py: one retry for an attempt that reached its limit, none for any other end."""
import json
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
                    patch.object(retry, "run_attempt", side_effect=[None, 0]), \
                    patch.object(retry.evidence, "read_summary", return_value={
                        "result": "unknown", "totalTestCount": 0, "passedTests": 0, "failedTests": 0,
                        "skippedTests": 0, "expectedFailures": 0, "testFailures": []}):
                self.assertEqual(0, retry.main(["runner", "60", "test"]))
            self.assertTrue((Path(directory) / "tests-attempt1.xcresult").exists())
            self.assertFalse(bundle.exists())
            self.assertIn("Attempt 1 reached its time limit", output.getvalue())
            self.assertIn("::warning title=A hosted run reached its step limit::", output.getvalue())

    def test_a_failed_case_followed_by_a_hang_does_not_start_a_replacement(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / "tests.xcresult"
            commands = Mock(side_effect=[None, 0])
            summary = {"result": "Failed", "totalTestCount": 3, "passedTests": 1,
                       "failedTests": 2, "skippedTests": 0, "expectedFailures": 0,
                       "testFailures": [{"testName": "testFailedTwice"}]}
            output = subprocess.CompletedProcess(args=[], returncode=0, stdout=json.dumps(summary))
            bundle.mkdir()
            with patch.dict(os.environ, IOS_TEST_RESULT_BUNDLE_PATH=str(bundle)), redirect_stdout(StringIO()), \
                    patch.object(retry, "run_attempt", commands), patch.object(subprocess, "run", return_value=output):
                self.assertEqual(124, retry.main(["runner", LIMIT, "test"]))
            self.assertEqual(1, commands.call_count)
            self.assertTrue(bundle.is_dir())

    def test_a_persisted_failure_blocks_a_timeout_retry_even_if_the_bundle_has_no_failures(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / "tests.xcresult"
            log = Path(directory) / "tests.log"
            log.write_text("Test Case '-[Kit.Tests testFails]' failed (0.01 seconds).\n" * 2)
            summary = {"result": "unknown", "totalTestCount": 0, "passedTests": 0,
                       "failedTests": 0, "skippedTests": 0, "expectedFailures": 0, "testFailures": []}
            commands = Mock(side_effect=[None, 0])
            with patch.dict(os.environ, IOS_TEST_RESULT_BUNDLE_PATH=str(bundle), IOS_TEST_ATTEMPT_LOG=str(log)), \
                    redirect_stdout(StringIO()), patch.object(retry, "run_attempt", commands), \
                    patch.object(retry.evidence, "read_summary", return_value=summary):
                self.assertEqual(124, retry.main(["runner", LIMIT, "test"]))
            self.assertEqual(1, commands.call_count)

    def test_missing_or_unreadable_bundle_blocks_a_timeout_retry(self):
        with tempfile.TemporaryDirectory() as directory:
            commands = Mock(side_effect=[None, 0])
            bundle = Path(directory) / "tests.xcresult"
            for path_exists in (False, True):
                if path_exists:
                    bundle.mkdir()
                with self.subTest(path_exists=path_exists), patch.dict(os.environ, IOS_TEST_RESULT_BUNDLE_PATH=str(bundle)), \
                        redirect_stdout(StringIO()), patch.object(retry, "run_attempt", commands), \
                        patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 1)):
                    self.assertEqual(124, retry.main(["runner", LIMIT, "test"]))
                commands.reset_mock(side_effect=True)
                commands.side_effect = [None, 0]

    def test_a_broken_output_pipe_reaps_the_ui_command(self):
        wrapper = SCRIPT.with_name("stop_after_failed_cases.py")
        with tempfile.TemporaryDirectory() as directory:
            pidfile = Path(directory) / "pid"
            child = ("import os, pathlib, signal, sys; pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); "
                     "print('started', flush=True); signal.pause()")
            proc = subprocess.Popen([sys.executable, "-I", str(wrapper), "0", sys.executable, "-c", child, str(pidfile)],
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            proc.stdout.close()
            try:
                self.assertEqual(128 + signal.SIGPIPE, proc.wait(timeout=15))
                with self.assertRaises(ProcessLookupError):
                    os.kill(int(pidfile.read_text()), 0)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
                if pidfile.exists():
                    try:
                        os.kill(int(pidfile.read_text()), signal.SIGKILL)
                    except ProcessLookupError:
                        pass

    def test_term_reaches_the_owned_session_and_returns_shell_signal_status(self):
        helper = "import os, signal; os.kill(os.getppid(), signal.SIGTERM); signal.pause()"
        with tempfile.TemporaryDirectory() as directory:
            pidfile = Path(directory) / "pid"
            # Keep the child separate from the wrapper and send TERM only to the wrapper after launch.
            script = "import os, pathlib, signal, sys; pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); " + helper
            proc = subprocess.Popen([sys.executable, str(SCRIPT), LIMIT, sys.executable, "-c", script, str(pidfile)],
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                self.assertEqual(143, proc.wait(timeout=15))
                with self.assertRaises(ProcessLookupError):
                    os.kill(int(pidfile.read_text()), 0)
            finally:
                if pidfile.exists():
                    try:
                        os.kill(int(pidfile.read_text()), signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()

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

        with ExitStack() as stack, patch.object(subprocess, "Popen", side_effect=start), \
                patch.object(retry, "KILL_GRACE_SECONDS", 0.3):
            self.assertIsNone(retry.run_attempt(command, 0))
            output, _ = child.communicate(b"probe\n")
        self.assertEqual(output, b"", "a child of the timed out command survived KILL")

    def test_a_child_gets_the_grace_to_clean_up_when_its_leader_ends_on_term_at_once(self):
        # The leader (a shell) ends on TERM. The child needs a moment to close its files, like xcodebuild with its bundle.
        command = ["bash", "-c", "(trap 'sleep 0.5; echo cleaned; exit 0' TERM; echo ready; while true; do sleep 0.1; done) & wait"]
        launch = subprocess.Popen
        child = None

        def start(*args, **kwargs):
            nonlocal child
            child = stack.enter_context(launch(*args, **kwargs, stdout=subprocess.PIPE))
            self.assertEqual(child.stdout.readline(), b"ready\n")
            return child

        with ExitStack() as stack, patch.object(subprocess, "Popen", side_effect=start):
            self.assertIsNone(retry.run_attempt(command, 0))
            output, _ = child.communicate()
        self.assertEqual(output, b"cleaned\n", "KILL came before the child finished its cleanup")

    def test_macos_must_confirm_that_the_group_disappeared_after_permission_denied(self):
        # Darwin can report EPERM while the last child exits. A live or inaccessible group blocks a retry.
        for platform, leader, probes, gone in (
            ("darwin", -15, [PermissionError, ProcessLookupError], True),
            ("darwin", None, [ProcessLookupError], False),
            ("darwin", -15, [None], False),
            ("darwin", -15, [PermissionError] * 10, False),
            ("linux", -15, [ProcessLookupError], False),
        ):
            process = Mock(pid=123, returncode=leader)
            process.wait.side_effect = [subprocess.TimeoutExpired("test", 60), leader]
            process.poll.return_value = leader
            check = Mock(side_effect=probes)
            first_probe = [True]

            def signal_group(pid, signum):
                if signum == signal.SIGTERM:
                    return None
                if signum == signal.SIGKILL:
                    raise PermissionError
                # The first probe is the poll of the grace period: the group is gone. The later ones confirm the KILL.
                if first_probe.pop() if first_probe else False:
                    raise ProcessLookupError
                return check()

            with self.subTest(platform=platform, leader=leader, probes=probes), patch.object(sys, "platform", platform), \
                    patch.object(subprocess, "Popen", return_value=process), patch("time.sleep"), \
                    patch.object(os, "killpg", side_effect=signal_group):
                if gone:
                    self.assertIsNone(retry.run_attempt(["test"], 60))
                else:
                    with self.assertRaises(PermissionError):
                        retry.run_attempt(["test"], 60)

    def test_a_group_that_ended_during_the_grace_gets_no_signal_and_no_error_from_the_last_kill(self):
        # The last KILL always goes through signal_group. For a group that is gone it finds no group: nothing is delivered.
        recorded = []
        original = retry.signal_group

        def record(process, signum):
            delivered = original(process, signum)
            recorded.append((signum, delivered))
            return delivered

        process = subprocess.Popen(["sleep", "30"], start_new_session=True)
        with patch.object(retry, "signal_group", record):
            retry.end_group(process)
        process.wait()
        self.assertEqual([(signal.SIGTERM, True), (signal.SIGKILL, False)], recorded)

    def test_the_group_probe_sees_a_live_group_and_a_refused_signal_for_an_exiting_leader(self):
        # macOS refuses the probe for an exiting leader; only a reaped leader makes the refusal mean "nothing alive".
        leader = lambda code: Mock(pid=1, returncode=code)
        with patch.object(os, "killpg", return_value=None):
            self.assertFalse(retry.group_gone(leader(None)))
        with patch.object(os, "killpg", side_effect=ProcessLookupError):
            self.assertTrue(retry.group_gone(leader(0)))
        with patch.object(os, "killpg", side_effect=PermissionError):
            self.assertFalse(retry.group_gone(leader(None)))
            self.assertTrue(retry.group_gone(leader(-15)))

    def test_a_wrong_call_is_a_usage_error(self):
        self.assertEqual(64, run("0", "true").returncode)
        self.assertEqual(64, run("abc", "true").returncode)
        self.assertEqual(64, run(LIMIT).returncode)


if __name__ == "__main__":
    unittest.main()
