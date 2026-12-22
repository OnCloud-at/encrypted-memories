"""Tests for run_with_timeout_retry.py: one retry for an attempt that reached its limit, none for any other end."""
import os
import signal
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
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
    def test_capture_preserves_a_failed_leader_while_a_descendant_holds_stdout(self):
        for elapsed, reads in (([0, 0, 1, 1], [True, False]), ([0, 1], [False])):
            child = Mock(pid=123)
            child.poll.side_effect = [None, 65, 65]
            retired = set()
            with self.subTest(elapsed=elapsed), patch.object(subprocess, "Popen", return_value=child), \
                    patch.object(retry.os, "set_blocking"), \
                    patch.object(retry.select, "select", return_value=([child.stdout], [], [])), \
                    patch.object(retry, "copy_output", side_effect=reads), \
                    patch.object(retry, "end_group", side_effect=lambda command: retired.add(command.pid)), \
                    patch.object(retry.time, "monotonic", side_effect=elapsed):
                self.assertEqual(65, retry.run_attempt(["test"], 1, BytesIO()))
            self.assertEqual({123}, retired)

    def test_a_leader_that_exits_before_term_keeps_its_status(self):
        for signal_delivered, exit_status, expected in ((False, 65, 65), (True, 65, 65),
                                                        (True, -signal.SIGTERM, None)):
            child = Mock(pid=123)
            child.poll.return_value = None
            child.wait.return_value = exit_status

            def send(_child, signum):
                return signal_delivered if signum == signal.SIGTERM else False

            with self.subTest(signal_delivered=signal_delivered, exit_status=exit_status), \
                    patch.object(subprocess, "Popen", return_value=child), patch.object(retry.os, "set_blocking"), \
                    patch.object(retry, "signal_group", side_effect=send), patch.object(retry, "group_gone", return_value=True), \
                    patch.object(retry, "copy_output", return_value=False), \
                    patch.object(retry.time, "monotonic", side_effect=[0, 1, 1]):
                self.assertEqual(expected, retry.run_attempt(["test"], 1, BytesIO()))

    def test_a_passing_summary_cannot_cover_tool_or_runner_failures(self):
        case = "Test Case '-[Kit.Tests testCase]'"
        passed = f"{case} started.\n{case} passed (0.01 seconds).\n"
        summary = {"result": "Passed", "totalTestCount": 1, "passedTests": 1,
                   "failedTests": 0, "skippedTests": 0, "expectedFailures": 0, "testFailures": []}
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "attempt.log"
            for diagnostic in (
                "xcodebuild: error: Failed to build project",
                "EncryptedMemoriesMobileTests-Runner (123) encountered an error "
                "(The test runner crashed while preparing to run tests)",
                "[ResourcePermit] action=acquire inte✘ Test stale() failed after 0.02 seconds with 1 issue.",
            ):
                log.write_text(passed + diagnostic + "\n")
                with self.subTest(diagnostic=diagnostic), patch.object(retry.evidence, "read_summary", return_value=summary):
                    self.assertFalse(retry.can_retry_bundle(directory, log))

    def test_device_repetitions_must_agree_with_the_aggregate_and_the_log(self):
        case = "Test Case '-[Kit.Tests testCase]'"
        counts = {"passedTests": 1, "failedTests": 0, "skippedTests": 0, "expectedFailures": 0}
        summary = {"result": "Passed", "totalTestCount": 1, **counts, "testFailures": []}
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "attempt.log"
            log.write_text(f"{case} started.\n{case} passed (0.01 seconds).\n")
            for fields, agrees in (({}, True), ({"failedTests": 1}, False), ({"passedTests": 2}, False)):
                bundle = dict(summary, devicesAndConfigurations=[dict(counts, **fields)])
                with self.subTest(fields=fields), patch.object(retry.evidence, "read_summary", return_value=bundle):
                    self.assertEqual(agrees, retry.can_retry_bundle(directory, log))

    def test_closed_stdout_during_the_timeout_report_returns_an_output_error(self):
        script = (f"import sys; sys.path.insert(0, {str(SCRIPT.parent)!r}); "
                  "import run_with_timeout_retry as retry; retry.run_attempt = lambda *a, **k: None; "
                  "sys.exit(retry.main(['wrapper', '1', 'test']))")
        with subprocess.Popen([sys.executable, "-c", script], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            child.stdout.close()
            self.assertEqual(74, child.wait(timeout=10), child.stderr.read().decode())

    def test_an_exited_leader_retires_its_group_before_draining_output(self):
        import stop_after_failed_cases as stop

        child = Mock(pid=123, returncode=65)
        child.poll.return_value = 65
        retired = set()

        def read_output(_fd, _size):
            if retired:
                return b"buffered output\n" if not output.getvalue() else b""
            raise AssertionError("the orphan pipe was read before retiring the group")

        console = Mock(buffer=BytesIO())
        with patch.object(stop.subprocess, "Popen", return_value=child), \
                patch.object(stop, "stop_command", side_effect=lambda command: retired.add(command.pid)), \
                patch.object(stop.signal, "signal"), patch.object(stop.os, "set_blocking"), \
                patch.object(stop.select, "select", return_value=([child.stdout], [], [])), \
                patch.object(stop.os, "read", side_effect=read_output), patch.object(stop.sys, "stdout", console):
            output = console.buffer
            self.assertEqual(65, stop.main(["wrapper", "0", "test"]))
        self.assertEqual(b"buffered output\n", output.getvalue())
        self.assertEqual({123}, retired)

    def test_timestamped_passes_break_a_streak_and_quoted_diagnostics_leave_it_intact(self):
        import stop_after_failed_cases as stop

        def lines(name, result, prefix=""):
            case = f"{prefix}Test Case '-[Kit.Tests {name}]'"
            return f"{case} started.\n{case} {result} (0.01 seconds).\n".encode().splitlines(keepends=True)

        before = lines("testA", "failed") + lines("testB", "failed")
        after = lines("testC", "failed")
        quoted = b"[ResourcePermit] action=acquire message: Test Case '-[Kit.Tests testQuoted]' passed (0.01 seconds).\n"
        for between, status in ((lines("testPass", "passed", "2026-12-01 11:22:33 "), 65), ([quoted], 123)):
            child = Mock(pid=123, returncode=65)
            console = Mock(buffer=BytesIO())
            with self.subTest(between=between), patch.object(stop.subprocess, "Popen", return_value=child), \
                    patch.object(stop.signal, "signal"), patch.object(stop, "stop_command"), \
                    patch.dict(os.environ, GITHUB_ACTIONS="true"), patch.object(stop.sys, "stdout", console), \
                    patch.object(stop, "output_lines", return_value=iter(before + between + after)):
                self.assertEqual(status, stop.main(["wrapper", "3", "test"]))
                self.assertNotIn("Uncertain UI test evidence", "".join(call.args[0] for call in console.write.call_args_list))

    def test_a_passing_bundle_requires_positive_and_consistent_log_evidence(self):
        case = "Test Case '-[Kit.Tests testCase]'"
        start = f"{case} started.\n"
        passed = f"{case} passed (0.01 seconds).\n"
        skipped = f"{case} skipped (0.01 seconds).\n"
        failed = f"  {case} failed (0.01 seconds).\n"
        summary = {"result": "Passed", "totalTestCount": 1, "passedTests": 1,
                   "failedTests": 0, "skippedTests": 0, "expectedFailures": 0, "testFailures": []}
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "attempt.log"
            for extra in ("** TEST FAILED **\n", "/src/Test.swift:42: error: -[Kit.Tests testCase] : XCTAssert failed\n",
                          "<unknown>:0: error: -[Kit.Tests testCase] : XCTAssert failed\n",
                          "error: Exited with unexpected signal code 11\n", failed * 2):
                log.write_text(start + passed + extra)
                with self.subTest(extra=extra), patch.object(retry.evidence, "read_summary", return_value=summary):
                    self.assertFalse(retry.can_retry_bundle(directory, log))
            log.write_text(start + skipped)
            with patch.object(retry.evidence, "read_summary", return_value=dict(summary, passedTests=0, skippedTests=1)):
                self.assertFalse(retry.can_retry_bundle(directory, log))

    def test_parameter_rows_belong_to_their_active_swift_testing_function(self):
        text = ("◇ Test run started.\n◇ Test example(n:) started.\n"
                "◇ Test case passing 1 argument n → 1 to example(n:) started.\n"
                "✔ Test example(n:) with 1 test case passed after 0.001 seconds.\n"
                "✔ Test run with 1 test passed after 0.001 seconds.\n")
        self.assertEqual(1, retry.swift_pass_count(text))
        with self.assertRaises(ValueError):
            retry.swift_pass_count(text.replace("to example", "to missing"))

    def test_term_during_capture_flush_cleans_up_the_group(self):
        child = Mock(pid=123)
        child.poll.return_value = child.wait.return_value = 0
        capture = Mock()
        capture.flush.side_effect = lambda: signal.raise_signal(signal.SIGTERM)
        retired = set()
        with patch.object(subprocess, "Popen", return_value=child), patch.object(retry.os, "set_blocking"), \
                patch.object(retry.select, "select", return_value=([child.stdout], [], [])), \
                patch.object(retry, "copy_output", return_value=False), \
                patch.object(retry, "end_group", side_effect=lambda command: retired.add(command.pid)):
            self.assertEqual(143, retry.run_attempt(["test"], 1, capture))
        self.assertEqual({123}, retired)

    def test_a_closed_stdout_reports_a_capture_error(self):
        with tempfile.TemporaryDirectory() as directory, \
                patch.dict(os.environ, IOS_TEST_ATTEMPT_LOG=str(Path(directory) / "attempt.log")), \
                subprocess.Popen([sys.executable, str(SCRIPT), LIMIT, "printf", "data"],
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            child.stdout.close()
            self.assertEqual(74, child.wait(timeout=10), child.stderr.read().decode())

    def test_darwin_reaps_an_exiting_leader_before_confirming_the_group_ended(self):
        child = Mock(pid=123)
        child.poll.side_effect = [None, 65, 65]
        signals = []

        def send(_pid, signum):
            signals.append(signum)
            if signum:
                raise PermissionError
            raise ProcessLookupError

        with patch.object(retry.sys, "platform", "darwin"), patch.object(retry.os, "killpg", side_effect=send), \
                patch.object(retry.time, "sleep"):
            self.assertFalse(retry.signal_group(child, signal.SIGTERM))
        self.assertEqual([signal.SIGTERM, 0], signals)

    def test_an_indented_pass_breaks_the_xctest_failure_streak(self):
        import stop_after_failed_cases as stop

        lines = []
        for name, result in (("testA", "failed"), ("testB", "failed"), ("testC", "passed"), ("testD", "failed")):
            case = f"Test Case '-[Kit.Tests {name}]'"
            indent = "  " if result == "passed" else ""
            lines.extend([f"{case} started.\n".encode(), f"{indent}{case} {result} (0.01 seconds).\n".encode()])
        child = Mock(pid=123, returncode=65)
        output = Mock(buffer=BytesIO())
        stopped = set()
        with patch.object(subprocess, "Popen", return_value=child), patch.object(signal, "signal"), \
                patch.dict(os.environ, GITHUB_ACTIONS="true"), patch.object(sys, "stdout", output), \
                patch.object(stop, "output_lines", return_value=iter(lines)), \
                patch.object(stop, "stop_command", side_effect=lambda command: stopped.add(command.pid)):
            self.assertEqual(65, stop.main(["wrapper", "3", "test"]))
        self.assertEqual({123}, stopped)
        self.assertNotIn("Uncertain UI test evidence", "".join(call.args[0] for call in output.write.call_args_list))

    def test_a_worker_verdict_cannot_consume_a_serial_start(self):
        import stop_after_failed_cases as stop

        active = set()
        stop.case_result("Test Case '-[Kit.Tests testA]' started.", active)
        with self.assertRaises(ValueError):
            stop.case_result("Test case 'Kit.Tests.testA()' failed on 'Phone' (0.01 seconds)", active)
        self.assertIsNone(stop.case_result(
            "[ResourcePermit] action=acquire message: Test Case '-[Kit.Tests testA]' failed (0.01 seconds).", active))
        self.assertEqual((("Kit.Tests", "testA"), "passed"),
                         stop.case_result("Test Case '-[Kit.Tests testA]' passed (0.01 seconds).", active))

    def test_ui_wrappers_do_not_require_the_package_retry_script(self):
        import runpy

        with patch.dict(sys.modules, package_test_retry=None):
            for path in (SCRIPT, SCRIPT.with_name("stop_after_failed_cases.py")):
                with self.subTest(path=path):
                    runpy.run_path(str(path))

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
            retired = set()

            def cleanup(command):
                retired.add(command.pid)
                end(command)

            with self.subTest(phase=phase), patch.object(subprocess, "Popen", return_value=child), \
                    patch.object(retry, "end_group", side_effect=cleanup):
                self.assertEqual(143, retry.run_attempt(["test"], 60 if phase == "wait" else 0))
            self.assertEqual({123}, retired)

    def test_fail_fast_retires_group_when_the_leader_dies_from_a_signal(self):
        import stop_after_failed_cases as stop

        child = Mock(pid=123, returncode=-signal.SIGTERM)
        child.stdout = BytesIO()
        child.poll.return_value = -signal.SIGTERM
        live = {child.pid}
        with patch.object(subprocess, "Popen", return_value=child), patch.object(signal, "signal"), \
                patch.object(stop, "output_lines", return_value=iter(())), \
                patch.object(stop, "stop_command", side_effect=lambda command: live.discard(command.pid)):
            self.assertEqual(143, stop.main(["wrapper", "0", "test"]))
        self.assertEqual(set(), live)

    def test_a_command_that_ends_by_itself_keeps_its_exit_status_and_runs_once(self):
        with tempfile.TemporaryDirectory() as directory:
            count = Path(directory) / "count"
            for status in (0, 3, 124):
                count.write_text("")
                done = run(LIMIT, "bash", "-c", f"echo x >> {count}; exit {status}")
                self.assertEqual(status, done.returncode)
                self.assertEqual(1, len(count.read_text().split()), "a failed test is never run again by this script")

    def test_a_surviving_process_cannot_replace_the_exit_status_or_hide_output(self):
        # The child keeps the pipe open after the leader ended, like a process that KILL has not ended yet.
        for status in (0, 65):
            capture, survivors = BytesIO(), []

            def survive(process):
                survivors.append(process.pid)
                self.addCleanup(os.killpg, process.pid, signal.SIGKILL)
                raise RuntimeError("group remains after KILL")

            command = ["bash", "-c", f"tail -f /dev/null & echo result; exit {status}"]
            with self.subTest(status=status), patch.object(retry, "end_group", side_effect=survive), \
                    patch.object(retry.subprocess, "run") as listing:
                self.assertEqual(status, retry.run_attempt(command, 60, capture))
                self.assertEqual(b"result\n", capture.getvalue())
                self.assertIn(str(survivors[0]), listing.call_args.args[0])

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

    def test_failed_or_expected_bundle_counts_block_a_retry(self):
        summary = {"result": "Passed", "totalTestCount": 2, "passedTests": 1,
                   "failedTests": 0, "skippedTests": 0, "expectedFailures": 0, "testFailures": []}
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / "tests.xcresult"
            bundle.mkdir()
            log = Path(directory) / "tests.log"

            def attempt(_command, _seconds, capture, **options):
                if options:
                    return 0
                capture.write(b"Test Case '-[Kit.Tests testPassed]' started.\n"
                              b"Test Case '-[Kit.Tests testPassed]' passed (0.01 seconds).\n")
                return None

            for count in ("failedTests", "expectedFailures"):
                with self.subTest(count=count), patch.dict(os.environ, IOS_TEST_RESULT_BUNDLE_PATH=str(bundle),
                                                          IOS_TEST_ATTEMPT_LOG=str(log)), redirect_stdout(StringIO()), \
                        patch.object(retry, "run_attempt", side_effect=attempt), \
                        patch.object(retry.evidence, "read_summary", return_value=dict(summary, **{count: 1})):
                    self.assertEqual(124, retry.main(["runner", LIMIT, "test"]))
                self.assertTrue(bundle.is_dir())

    def test_a_persisted_failure_blocks_a_timeout_retry_even_if_the_bundle_has_no_failures(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / "tests.xcresult"
            bundle.mkdir()
            log = Path(directory) / "tests.log"
            summary = {"result": "Passed", "totalTestCount": 1, "passedTests": 1,
                       "failedTests": 0, "skippedTests": 0, "expectedFailures": 0, "testFailures": []}

            def attempt(_command, _seconds, capture, **options):
                if options:
                    return 0
                capture.write(b"Test Case '-[Kit.Tests testFails]' started.\n"
                              b"Test Case '-[Kit.Tests testFails]' failed (0.01 seconds).\n"
                              b"Test Case '-[Kit.Tests testPasses]' started.\n"
                              b"Test Case '-[Kit.Tests testPasses]' passed (0.01 seconds).\n")
                return None

            with patch.dict(os.environ, IOS_TEST_RESULT_BUNDLE_PATH=str(bundle), IOS_TEST_ATTEMPT_LOG=str(log)), \
                    redirect_stdout(StringIO()), patch.object(retry, "run_attempt", side_effect=attempt), \
                    patch.object(retry.evidence, "read_summary", return_value=summary):
                self.assertEqual(124, retry.main(["runner", LIMIT, "test"]))
            self.assertTrue(bundle.is_dir())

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

        child = Mock(pid=123, stdout=BytesIO())
        remaining = {child.pid}
        closed = set()
        child.wait.side_effect = lambda: closed.add(child.pid) if child.stdout.closed else None
        with patch.object(subprocess, "Popen", return_value=child), patch.object(signal, "signal"), \
                patch.object(stop, "output_lines", return_value=iter([b"started\n"])), \
                patch.object(stop, "stop_command", side_effect=lambda command: remaining.discard(command.pid)), \
                patch.object(os, "dup2"), patch.object(sys, "stdout", Mock(fileno=Mock(return_value=1))) as output:
            output.buffer.write.side_effect = BrokenPipeError
            self.assertEqual(128 + signal.SIGPIPE, stop.main(["wrapper", "0", "test"]))
        self.assertEqual(set(), remaining)
        self.assertEqual({child.pid}, closed)

    def test_a_second_hang_ends_with_status_124_and_a_third_run_never_starts(self):
        output = StringIO()
        with redirect_stdout(output), patch.object(retry, "run_attempt", side_effect=[None, None, 0]), \
                patch.object(retry, "can_retry_bundle", return_value=True):
            self.assertEqual(124, retry.main(["runner", "60", "test"]))
        self.assertIn("Attempt 2 also reached the time limit", output.getvalue())

    def test_a_child_that_ignores_term_does_not_survive_the_leader(self):
        process = Mock(pid=123)
        state = {"elapsed": 0, "leader_alive": True, "child_alive": True}

        def send(command, signum):
            self.assertIs(process, command)
            if signum == signal.SIGTERM:
                state["leader_alive"] = False
            else:
                self.assertGreaterEqual(state["elapsed"], retry.KILL_GRACE_SECONDS)
                state["child_alive"] = False
            return True

        def wait(duration):
            state["elapsed"] += duration

        with patch.object(retry, "signal_group", side_effect=send), \
                patch.object(retry, "group_gone", side_effect=lambda _: not (state["leader_alive"] or state["child_alive"])), \
                patch.object(retry.time, "monotonic", side_effect=lambda: state["elapsed"]), \
                patch.object(retry.time, "sleep", side_effect=wait):
            retry.end_group(process)
        self.assertFalse(state["leader_alive"])
        self.assertFalse(state["child_alive"])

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

    def test_a_group_ending_during_grace_allows_the_final_probe(self):
        process = Mock(pid=123, returncode=65)
        group_present = True
        delivered = set()

        def send(pid, signum):
            nonlocal group_present
            self.assertEqual(process.pid, pid)
            if not group_present:
                raise ProcessLookupError
            if signum:
                group_present = False
                delivered.add(signum)

        with patch.object(os, "killpg", side_effect=send):
            retry.end_group(process)
        self.assertFalse(group_present)
        self.assertEqual({signal.SIGTERM}, delivered)

    def test_the_group_probe_sees_a_live_group_and_a_refused_signal_for_an_exiting_leader(self):
        # An exiting leader does not tell us whether any descendants are alive.
        leader = lambda code: Mock(pid=1, returncode=code)
        with patch.object(os, "killpg", return_value=None):
            self.assertFalse(retry.group_gone(leader(None)))
        with patch.object(os, "killpg", side_effect=ProcessLookupError):
            self.assertTrue(retry.group_gone(leader(0)))
        with patch.object(os, "killpg", side_effect=PermissionError):
            self.assertFalse(retry.group_gone(leader(None)))
            self.assertFalse(retry.group_gone(leader(-15)))

    def test_a_wrong_call_is_a_usage_error(self):
        self.assertEqual(64, run("0", "true").returncode)
        self.assertEqual(64, run("abc", "true").returncode)
        self.assertEqual(64, run(LIMIT).returncode)


if __name__ == "__main__":
    unittest.main()
