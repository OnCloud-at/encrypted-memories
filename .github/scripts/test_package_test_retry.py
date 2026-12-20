"""Tests for package_test_retry.py: when failed XCTest cases may run once more, and what the report lists."""
import os
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import package_test_retry as retry  # noqa: E402

# Lines in the shape of `swift test` output (recorded with Swift 6.4 on a package with XCTest and Swift Testing).
XCTEST_FAILS = """Test Case '-[Kit.TimingTests testTickCoalesces]' started.
/work/Tests/TimingTests.swift:15: error: -[Kit.TimingTests testTickCoalesces] : XCTAssertEqual failed: ("2") is not equal to ("1")
Test Case '-[Kit.TimingTests testTickCoalesces]' failed (0.002 seconds).
Test Case '-[Kit.TimingTests testChecks]' started.
Test Case '-[Kit.TimingTests testChecks]' passed (0.000 seconds).
Test Case '-[Kit.Outer.Probe testHealthRace]' started.
/work/Tests/Probe.swift:9: error: -[Kit.Outer.Probe testHealthRace] : failed: caught error: "late"
Test Case '-[Kit.Outer.Probe testHealthRace]' failed (0.001 seconds).
	 Executed 3 tests, with 2 failures (0 unexpected) in 0.073 (0.073) seconds
"""
SWIFT_TESTING_RETRIED = """◇ Test run started.
◇ Test tickWaits() started.
✘ Test tickWaits() recorded an issue at Ticks.swift:22:39: Expectation failed: ready
◇ Test tickWaits() started (repetition 2).
✔ Test tickWaits() passed after 0.001 seconds.
◇ Test steady() started.
✔ Test steady() passed after 0.001 seconds.
✔ Test run with 2 tests in 1 suite passed after 0.002 seconds.
"""
SWIFT_TESTING_FAILS = """◇ Test alwaysRed() started.
✘ Test alwaysRed() recorded an issue at Red.swift:3:9: Expectation failed: false
◇ Test alwaysRed() started (repetition 2).
✘ Test alwaysRed() recorded an issue at Red.swift:3:9: Expectation failed: false
✘ Test alwaysRed() failed after 0.001 seconds with 1 issue.
✘ Test run with 1 test in 1 suite failed after 0.001 seconds with 1 issue.
"""


class FilterTests(unittest.TestCase):
    def test_crash_diagnostics_block_retry_but_xctest_failure_counts_do_not(self):
        self.assertIsNotNone(retry.retry_filter(XCTEST_FAILS)[0])
        for diagnostic in ("*** Signal 11: Backtracing from 0x123 done ***", "  error: fatalError"):
            with self.subTest(diagnostic=diagnostic):
                self.assertIsNone(retry.retry_filter(XCTEST_FAILS + diagnostic + "\n")[0])

    def test_a_failed_suite_or_run_cannot_verify_passing_retry_cases(self):
        names = ("Kit.TimingTests testTickCoalesces", "Kit.Outer.Probe testHealthRace")
        passed = "".join(f"Test Case '-[{name}]' started.\nTest Case '-[{name}]' passed (0.01 seconds).\n"
                         for name in names)
        with tempfile.TemporaryDirectory() as directory:
            first, second = (Path(directory) / name for name in ("first.log", "second.log"))
            first.write_text(XCTEST_FAILS)
            with patch.object(retry, "swift_results", return_value=({}, {})):
                command = ["package_test_retry.py", "verify", str(first), str(second)]
                second.write_text(passed)
                self.assertEqual(0, retry.command(command))
                for diagnostic in ("Test Suite 'All tests' failed at 2026-12-01", "  Executed 2 tests, with 1 failure (0 unexpected)"):
                    second.write_text(passed + diagnostic + "\n")
                    with self.subTest(diagnostic=diagnostic):
                        self.assertEqual(1, retry.command(command))

    def test_a_partial_start_or_quoted_verdict_cannot_hide_an_unfinished_case(self):
        start = "Test Case '-[Kit.Tests testUnfinished]' started"
        for tail in (start, start.replace("Kit.", ""),
                     start + ".\nDiagnostic: Test Case '-[Kit.Tests testUnfinished]' passed (0.01 seconds)."):
            with self.subTest(tail=tail):
                self.assertIsNone(retry.retry_filter(XCTEST_FAILS + tail)[0])

    def test_failed_xctest_cases_become_one_anchored_filter_with_their_full_type_names(self):
        expression, reason = retry.retry_filter(XCTEST_FAILS)
        self.assertEqual("", reason)
        self.assertEqual(r"^Kit\.TimingTests/testTickCoalesces$|^Kit\.Outer\.Probe/testHealthRace$", expression)

    def test_a_swift_testing_test_that_passed_on_its_repetition_does_not_block_the_retry(self):
        expression, _ = retry.retry_filter(XCTEST_FAILS + SWIFT_TESTING_RETRIED)
        self.assertIsNotNone(expression)

    def test_a_swift_testing_test_that_failed_in_its_last_repetition_blocks_the_retry(self):
        expression, reason = retry.retry_filter(XCTEST_FAILS + SWIFT_TESTING_FAILS)
        self.assertIsNone(expression)
        self.assertIn("Swift Testing", reason)

    def test_a_swiftpm_target_failure_cannot_hide_behind_a_passing_repetition(self):
        log = XCTEST_FAILS + SWIFT_TESTING_RETRIED + """Note: Some test targets reported failures:
  - Kit (XCTest)
  - Kit (Swift Testing)
"""
        self.assertIsNone(retry.retry_filter(log)[0])

    def test_a_run_without_a_failed_xctest_case_is_not_retried(self):
        for text in ("", SWIFT_TESTING_FAILS, "error: fatalError\n", "Test Case '-[Kit.A testB]' passed (0.1 seconds).\n"):
            self.assertIsNone(retry.retry_filter(text)[0], text)

    def test_an_error_that_no_failed_case_explains_blocks_the_retry(self):
        for extra in ("error: Exited with unexpected signal code 11\n", "Fatal error: out of range\n",
                      "/work/Sources/Model.swift:4:7: error: cannot find 'x' in scope\n"):
            expression, reason = retry.retry_filter(XCTEST_FAILS + extra)
            self.assertIsNone(expression, extra)
            self.assertIn("no failed XCTest case explains", reason)

    def test_text_that_only_contains_the_word_error_does_not_block_the_retry(self):
        # Shapes of the queue run 48759665312 that the hosted log holds next to the failed case: the source line that a
        # compiler warning quotes (with colour codes), a CoreData message of the test host, and test names with an error argument.
        harmless = (
            "/work/Sources/Bridge.swift:165:56: \x1b[1;33mwarning: \x1b[1;39mconverting non-Sendable function value\x1b[0;0m\n"
            " \x1b[0;36m167 |\x1b[0;0m         func cancellationCleanupFailed(filename: String, error: any Error) {\n"
            "CoreData: error: addPersistentStoreWithType:configuration:URL:options:error: returned error NSCocoaErrorDomain\n"
            "CoreData: error: \tNSUnderlyingError : Error Domain=NSCocoaErrorDomain Code=4097\n"
            "◇ Test case passing 1 argument error → .notDownloadable to aFailure(error:) started.\n"
        )
        expression, reason = retry.retry_filter(XCTEST_FAILS + harmless)
        self.assertEqual("", reason)
        self.assertIsNotNone(expression)

    def test_a_coloured_compiler_error_or_a_crash_line_still_blocks_the_retry(self):
        for extra in ("/work/Sources/Model.swift:4:7: \x1b[1;31merror: \x1b[1;39mcannot find 'x' in scope\x1b[0;0m\n",
                      "/work/Sources/Model.swift:4: Fatal error: Index out of range\n",
                      "[ResourcePermit] x/work/Tests/A.swift:9: Fatal error: boom\n",
                      "error: Exited with unexpected signal code 6\n",
                      "Test Case '-[Kit.A testB]' started.\nerror: Exited with unexpected signal code 11\n"):
            expression, reason = retry.retry_filter(XCTEST_FAILS + extra)
            self.assertIsNone(expression, extra)
            self.assertIn("no failed XCTest case explains", reason)

    def test_more_failed_cases_than_the_limit_point_to_a_broken_runner(self):
        many = "".join(f"Test Case '-[Kit.A test{n}]' started.\nTest Case '-[Kit.A test{n}]' failed (0.1 seconds).\n" for n in range(retry.MAX_CASES + 1))
        expression, reason = retry.retry_filter(many)
        self.assertIsNone(expression)
        self.assertIn("broken runner", reason)
        few = "".join(f"Test Case '-[Kit.A test{n}]' started.\nTest Case '-[Kit.A test{n}]' failed (0.1 seconds).\n" for n in range(retry.MAX_CASES))
        self.assertIsNotNone(retry.retry_filter(few)[0])

    def test_a_retry_needs_one_verdict_for_each_fully_qualified_case(self):
        start = "Test Case '-[Kit.Other testMissing]' started.\n"
        quoted = ("[ResourcePermit] action=acquire message: Test Case '-[Kit.Other testMissing]'"
                  " passed (0.03 seconds).\n")
        xctest = "Test Case '-[TimingTests testTick]'"
        unqualified = f"{xctest} started.\n{xctest} failed (0.03 seconds).\n"
        for text in (XCTEST_FAILS * 2, XCTEST_FAILS + "  " + start, XCTEST_FAILS + start + quoted, unqualified):
            with self.subTest(text=text):
                self.assertIsNone(retry.retry_filter(text)[0])

    def test_interleaved_output_cannot_omit_a_failed_case_or_hide_another_failure(self):
        prefix = "[ResourcePermit] action=acquire inte"
        terminal = "Test Case '-[Kit.Outer.Probe testHealthRace]' failed"
        first = XCTEST_FAILS.replace(terminal, prefix + terminal)
        self.assertEqual(retry.retry_filter(XCTEST_FAILS), retry.retry_filter(first))
        for log in (first.replace(terminal, "missing result"),
                    first + prefix + "✘ Test stale() failed after 0.02 seconds with 1 issue.\n",
                    first + prefix + "error: Exited with unexpected signal code 11\n",
                    first + "◇ Test run started.\n◇ Test late() started.\n",
                    first.replace("XCTAssertEqual", "Fatal error: Index out of range"),
                    first.replace("XCTAssertEqual", "error: Exited with unexpected signal code 11"),
                    first.replace("XCTAssertEqual", "/work/A.swift:1: error: -[Kit.Other testMissing] : failed"),
                    first + "/work/A.swift:1: error: -[Kit.Other testMissing] : XCTAssert failed\n"):
            with self.subTest(log=log):
                self.assertIsNone(retry.retry_filter(log)[0], log)


class ReportTests(unittest.TestCase):
    def test_the_report_lists_swift_testing_repetitions_and_xctest_retries_that_passed(self):
        second = ("Test Case '-[Kit.TimingTests testTickCoalesces]' passed (0.001 seconds).\n"
                  "Test Case '-[Kit.Outer.Probe testHealthRace]' failed (0.001 seconds).\n")
        with tempfile.TemporaryDirectory() as directory:
            summary = Path(directory) / "summary"
            env = {**os.environ, "GITHUB_STEP_SUMMARY": str(summary), "GITHUB_ACTIONS": "true"}
            first = Path(directory) / "first.log"
            first.write_text(XCTEST_FAILS + SWIFT_TESTING_RETRIED)
            again = Path(directory) / "second.log"
            again.write_text(second)
            done = subprocess.run([sys.executable, str(HERE / "package_test_retry.py"), "report", "Kit", str(first), str(again)],
                                  capture_output=True, text=True, env=env)
            self.assertEqual(0, done.returncode, done.stderr)
            self.assertIn("- tickWaits() (Swift Testing)", done.stdout)
            self.assertIn("- Kit.TimingTests testTickCoalesces (XCTest)", done.stdout)
            self.assertNotIn("testHealthRace (XCTest)", done.stdout, "a case that failed again did not pass on its retry")
            self.assertIn("::warning title=Tests of Kit passed only on a retry::", done.stdout)
            self.assertIn("- tickWaits() (Swift Testing)", summary.read_text())

    def test_a_swift_testing_test_that_failed_in_both_repetitions_is_not_listed(self):
        self.assertEqual([], retry.passed_on_repetition(SWIFT_TESTING_FAILS))

    def test_archived_argument_repetitions_use_the_name_without_the_argument(self):
        log = """◇ Test case passing 1 argument value → 1 to row(_:) started (repetition 2).
✔ Test row(_:) with 2 test cases passed after 0.001 seconds.
◇ Test case passing 1 argument value → 1 to "Many scenarios" started (repetition 2).
✔ Test "Many scenarios" with 3 test cases passed after 0.001 seconds.
"""
        self.assertEqual(["row(_:)", '"Many scenarios"'], retry.passed_on_repetition(log))

    def test_a_run_without_a_retry_says_so_and_writes_no_annotation(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "log"
            log.write_text("Test Case '-[Kit.A testB]' passed (0.1 seconds).\n")
            done = subprocess.run([sys.executable, str(HERE / "package_test_retry.py"), "report", "Kit", str(log)],
                                  capture_output=True, text=True, env={**os.environ, "GITHUB_ACTIONS": "true"})
            self.assertEqual(0, done.returncode)
            self.assertIn("no test passed only on a retry", done.stdout)
            self.assertNotIn("::warning", done.stdout)


class CommandLineTests(unittest.TestCase):
    def test_filter_exits_one_with_the_reason_when_the_run_is_not_retriable(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "log"
            log.write_text(SWIFT_TESTING_FAILS)
            done = subprocess.run([sys.executable, str(HERE / "package_test_retry.py"), "filter", str(log)], capture_output=True, text=True)
            self.assertEqual(1, done.returncode)
            self.assertEqual("", done.stdout)
            self.assertIn("[tests] not retried:", done.stderr)

    def test_a_wrong_call_is_a_usage_error(self):
        done = subprocess.run([sys.executable, str(HERE / "package_test_retry.py"), "nothing"], capture_output=True, text=True)
        self.assertEqual(64, done.returncode)


if __name__ == "__main__":
    unittest.main()
