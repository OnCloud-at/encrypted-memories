"""Tests for run_with_timeout_retry.py: one retry for an attempt that reached its limit, none for any other end."""
import json
import os
import signal
import subprocess
import sys
import tempfile
import unittest
from contextlib import ExitStack, redirect_stdout
from io import BytesIO, StringIO
from pathlib import Path
from unittest.mock import Mock, patch

import run_with_timeout_retry as retry

SCRIPT = Path(__file__).resolve().parent / "run_with_timeout_retry.py"
LIMIT = "60"


def run(*command):
    return subprocess.run([sys.executable, str(SCRIPT), *command], capture_output=True, text=True, timeout=60)


@patch.dict(os.environ, GITHUB_STEP_SUMMARY="", IOS_TEST_RESULT_BUNDLE_PATH="")
class RunWithTimeoutRetryTests(unittest.TestCase):
    def test_timeout_retry_requires_complete_agreeing_evidence(self):
        start = "Test Case '-[Kit.Tests testCase]' started.\n"
        fail = "Test Case '-[Kit.Tests testCase]' failed (0.01 seconds).\n"
        passed = "Test Case '-[Kit.Tests testCase]' passed (0.01 seconds).\n"
        summary = {"result": "Passed", "totalTestCount": 0, "passedTests": 0, "failedTests": 0,
                   "skippedTests": 0, "expectedFailures": 0, "testFailures": []}
        parallel = "Test case 'Tests.testCase()' failed on 'Phone' (0.01 seconds)\n"
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "attempt.log"
            one_pass = dict(summary, totalTestCount=1, passedTests=1)
            two_passes = dict(summary, totalTestCount=2, passedTests=2)
            other_start = start.replace("testCase", "testUnfinished")
            for text, record in ((start + fail + start, summary), (parallel * 2, summary),
                                 (start + passed + other_start, one_pass), (start + passed, two_passes),
                                 ((start + fail).replace("Kit.", "") * 2, summary),
                                 ((start + fail) * 2 + start + passed, dict(summary, totalTestCount=1, passedTests=1)),
                                 (start + passed, summary), ("", {k: v for k, v in summary.items() if k != "result"})):
                log.write_text(text)
                with self.subTest(text=text, record=record), patch.object(retry.evidence, "read_summary", return_value=record):
                    self.assertFalse(retry.can_retry_bundle(directory, log))
            with patch.object(retry.evidence, "read_summary", return_value=summary):
                self.assertFalse(retry.can_retry_bundle(directory, ""))

    def test_a_swift_testing_run_needs_one_complete_pass_for_each_case(self):
        start = "◇ Test library() started.\n"
        passed = "✔ Test library() passed after 0.001 seconds.\n"
        summary = {"result": "Passed", "totalTestCount": 1, "passedTests": 1,
                   "failedTests": 0, "skippedTests": 0, "expectedFailures": 0, "testFailures": []}
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(retry.evidence, "read_summary", return_value=summary):
            log = Path(directory) / "attempt.log"
            for cases, complete in ((start + passed, True), (start, False), (passed, False),
                                    ((start + passed) * 2, False), (start + passed + start, False)):
                with self.subTest(cases=cases):
                    log.write_text("◇ Test run started.\n" + cases + "✔ Test run with 1 test passed after 1.0 seconds.\n")
                    self.assertEqual(complete, retry.can_retry_bundle(directory, log))

    def test_a_case_that_used_both_iterations_cannot_start_a_replacement(self):
        start = "Test Case '-[Kit.Tests testCase]' started.\n"
        failed = "Test Case '-[Kit.Tests testCase]' failed (0.01 seconds).\n"
        passed = "Test Case '-[Kit.Tests testCase]' passed (0.01 seconds).\n"
        summary = {"result": "Passed", "totalTestCount": 1, "passedTests": 1,
                   "failedTests": 0, "skippedTests": 0, "expectedFailures": 0, "testFailures": []}
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(retry.evidence, "read_summary", return_value=summary):
            log = Path(directory) / "attempt.log"
            log.write_text(start + failed + start + passed)
            self.assertFalse(retry.can_retry_bundle(directory, log))

    def test_a_child_terminated_by_signal_returns_its_shell_status(self):
        self.assertEqual(143, run(LIMIT, "bash", "-c", 'kill -TERM "$$"').returncode)

    def test_the_attempt_captures_output_and_reports_a_capture_failure(self):
        with tempfile.TemporaryDirectory() as directory, \
                patch.dict(os.environ, IOS_TEST_ATTEMPT_LOG=str(Path(directory) / "attempt.log")):
            done = run(LIMIT, "bash", "-c", "printf 'one\\ntwo\\n'; exit 65")
            self.assertEqual(65, done.returncode, done.stderr)
            self.assertEqual("one\ntwo\n", done.stdout)
            self.assertEqual(done.stdout, Path(os.environ["IOS_TEST_ATTEMPT_LOG"]).read_text())
        capture = Mock()
        capture.write.side_effect = OSError("capture sink closed")
        self.assertEqual(74, retry.run_attempt(["printf", "data"], 10, capture))

    def test_term_at_wait_and_during_cleanup_preserves_status(self):
        for phase in ("wait", "timeout", "cleanup"):
            child = Mock(pid=123)

            def wait(timeout=None):
                if timeout is None:
                    return -signal.SIGTERM
                if phase == "wait":
                    signal.raise_signal(signal.SIGTERM)
                raise subprocess.TimeoutExpired("test", timeout)

            def end(_):
                if phase != "wait":
                    signal.raise_signal(signal.SIGTERM)
                if phase == "cleanup":
                    raise RuntimeError("group remains after KILL")

            child.wait.side_effect = wait
            with self.subTest(phase=phase), patch.object(subprocess, "Popen", return_value=child), \
                    patch.object(retry, "end_group", side_effect=end) as cleanup:
                self.assertEqual(143, retry.run_attempt(["test"], 60 if phase == "wait" else 0))
                cleanup.assert_called_once_with(child)

    def test_fail_fast_retires_group_when_the_leader_dies_from_a_signal(self):
        import stop_after_failed_cases as stop

        child = Mock(pid=123, returncode=-signal.SIGTERM)
        child.stdout = BytesIO()
        child.poll.return_value = -signal.SIGTERM
        with patch.object(subprocess, "Popen", return_value=child), patch.object(signal, "signal"), \
                patch.object(stop, "output_lines", return_value=iter(())), patch.object(stop, "stop_command") as cleanup:
            self.assertEqual(143, stop.main(["wrapper", "0", "test"]))
        cleanup.assert_called_once_with(child)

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
            log = Path(directory) / "test.log"

            def attempt(_command, _seconds, capture, **options):
                if capture.tell() == 0:
                    self.assertEqual({}, options)
                    capture.write(b"Test Case '-[Kit.Tests testPassed]' started.\n"
                                  b"Test Case '-[Kit.Tests testPassed]' passed (0.01 seconds).\n")
                    return None
                self.assertEqual("", options["env"]["IOS_TEST_EXTRA_XCODEBUILD_ARGS"])
                return 0

            with patch.dict(os.environ, IOS_TEST_RESULT_BUNDLE_PATH=str(bundle), IOS_TEST_ATTEMPT_LOG=str(log),
                            IOS_TEST_EXTRA_XCODEBUILD_ARGS=retry.HOSTED_RETRY_FLAGS), \
                    redirect_stdout(output), patch.object(retry, "run_attempt", side_effect=attempt), \
                    patch.object(retry.evidence, "read_summary", return_value={
                        "result": "Passed", "totalTestCount": 1, "passedTests": 1, "failedTests": 0,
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
                with self.subTest(path_exists=path_exists), patch.dict(os.environ, IOS_TEST_RESULT_BUNDLE_PATH=str(bundle),
                                                                      IOS_TEST_ATTEMPT_LOG=str(Path(directory) / "test.log")), \
                        redirect_stdout(StringIO()), patch.object(retry, "run_attempt", commands), \
                        patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 1)):
                    self.assertEqual(124, retry.main(["runner", LIMIT, "test"]))
                commands.reset_mock(side_effect=True)
                commands.side_effect = [None, 0]

    def test_a_broken_output_pipe_reaps_the_ui_command(self):
        import stop_after_failed_cases as stop

        child = Mock(stdout=BytesIO())
        with patch.object(subprocess, "Popen", return_value=child), patch.object(signal, "signal"), \
                patch.object(stop, "output_lines", return_value=iter([b"started\n"])), \
                patch.object(stop, "stop_command") as cleanup, patch.object(os, "dup2"), \
                patch.object(sys, "stdout", Mock(fileno=Mock(return_value=1))) as output:
            output.buffer.write.side_effect = BrokenPipeError
            self.assertEqual(128 + signal.SIGPIPE, stop.main(["wrapper", "0", "test"]))
        cleanup.assert_called_once_with(child)
        self.assertTrue(child.stdout.closed)
        child.wait.assert_called_once()

    def test_a_second_hang_ends_with_status_124_and_a_third_run_never_starts(self):
        output = StringIO()
        with redirect_stdout(output), patch.object(retry, "run_attempt", side_effect=[None, None, 0]), \
                patch.object(retry, "can_retry_bundle", return_value=True):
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
        child = Mock(returncode=-signal.SIGTERM)
        elapsed = 0

        def advance(duration):
            nonlocal elapsed
            elapsed += duration

        signals = []

        def send(process, signum):
            self.assertIs(process, child)
            delivered = elapsed < 2
            signals.append((signum, delivered))
            return delivered

        with patch.object(retry, "signal_group", side_effect=send), \
                patch.object(retry, "group_gone", side_effect=lambda _: elapsed >= 2), \
                patch.object(retry.time, "monotonic", side_effect=lambda: elapsed), \
                patch.object(retry.time, "sleep", side_effect=advance):
            retry.end_group(child)
        self.assertEqual(signals, [(signal.SIGTERM, True), (signal.SIGKILL, False)])
        self.assertGreaterEqual(elapsed, 2)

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
            process.wait.return_value = leader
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
                    self.assertIsNone(retry.run_attempt(["test"], 0))
                else:
                    with self.assertRaises(PermissionError):
                        retry.run_attempt(["test"], 0)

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
