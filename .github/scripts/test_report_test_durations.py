"""Tests for report_test_durations.py (slowest tests and ratchet) and capture_test_log.sh."""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
SCRIPT = HERE / "report_test_durations.py"
CAPTURE = HERE / "capture_test_log.sh"

LOG = "\n".join([
    "2026-12-07T07:35:05.5558370Z Test Case '-[UploadFeatureTests.RunnerTests testOne]' passed (0.315 seconds).",
    "2026-12-07T07:35:05.5558371Z Test Case '-[UploadFeatureTests.RunnerTests testTwo]' failed (2.000 seconds).",
    "2026-12-07T07:35:05.5558372Z Test Case '-[UploadFeatureTests.RunnerTests testSkipped]' skipped (0.001 seconds).",
    "2026-12-07T07:35:05.5558373Z Test Suite 'RunnerTests' passed at 2026-12-07 07:35:05.555. Executed 2 tests in 2.315 (2.4) seconds",
    "2026-12-07T07:45:26.3971290Z ✔ Test aBlankQueryKeepsEveryAlbum() passed after 0.250 seconds.",
    "2026-12-07T07:45:30.8562580Z ✔ Test everyOtherState(state:) with 11 test cases passed after 4.000 seconds.",
    "2026-12-07T07:45:30.8562581Z ✘ Test aFailingCase() failed after 1.000 seconds with 1 issue.",
    "2026-12-07T07:45:30.8562582Z ◇ Test case passing 1 argument state → .x to everyOtherState(state:) started.",
    "2026-12-07T07:45:30.8562583Z ✔ Suite SomeSuite passed after 9.000 seconds.",
    "2026-12-07T07:45:30.8562584Z ✔ Test run with 4 tests in 1 suites passed after 99.000 seconds.",
    "2026-12-07T08:17:01.8274740Z ​✔ Test afterAZeroWidthSpace() passed after 0.500 seconds.",
    "Test Case '-[NoTimestamp.Tests testPlain]' passed (0.100 seconds).",
])
SUM = 0.315 + 2.0 + 0.25 + 4.0 + 1.0 + 0.5 + 0.1

# Hosted iOS log from merge-queue run 49312432039, job 151733484757.
WRAPPED_LOG = (
    "2026-12-14T15:29:04.7586270Z ✔ Test productionScreenLeavesActionsUnwiredUntil"
    "2026-12-14 15:28:54.937168+0000 EncryptedMemoriesMobile[70741:188126] [UIHitch] "
    "[UIHitch] event=gridActivity gridActive=true window=false displayLink=false warmInFlight=false "
    "aheadWarm=false items=10\n"
    "2026-12-14T15:29:04.7906170Z Qualification() passed after 3.293 seconds.\n"
    "2026-12-14T15:29:04.8806900Z ◇ Test aDrawnKnownPlaceholderRevealsTheProductionScreenWithoutThumbnailBytes"
    "(listingCompleted:) started.\n"
)


def load_module():
    import importlib.util
    spec = importlib.util.spec_from_file_location("report_test_durations", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


durations = load_module()


class Workspace(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.directory.name)
        self.addCleanup(self.directory.cleanup)
        self.log = self.root / "tests.log"
        self.baseline = self.root / "baseline.json"
        self.summary = self.root / "summary.md"

    def write_log(self, text=LOG):
        self.log.write_text(text, encoding="utf-8")

    def write_baseline(self, data):
        self.baseline.write_text(json.dumps(data), encoding="utf-8")

    def run_report(self, *args):
        env = dict(os.environ, GITHUB_STEP_SUMMARY=str(self.summary))
        return subprocess.run([sys.executable, str(SCRIPT), str(self.log), *args], capture_output=True, text=True,
                              env=env)


class ParseTests(unittest.TestCase):
    def test_both_formats_are_read_and_nothing_else(self):
        found = durations.parse_durations(LOG)
        self.assertEqual([
            ("UploadFeatureTests.RunnerTests testOne", 0.315), ("UploadFeatureTests.RunnerTests testTwo", 2.0),
            ("aBlankQueryKeepsEveryAlbum()", 0.25), ("everyOtherState(state:)", 4.0), ("aFailingCase()", 1.0),
            ("afterAZeroWidthSpace()", 0.5), ("NoTimestamp.Tests testPlain", 0.1)], found)

    def test_a_log_without_a_duration_gives_nothing(self):
        self.assertEqual([], durations.parse_durations("Build complete!\nExecuted 0 tests\n"))

    def test_an_app_diagnostic_can_split_a_swift_testing_result(self):
        expected = [("productionScreenLeavesActionsUnwiredUntilQualification()", 3.293)]
        decorated = "\n".join("iOS verification\tUNKNOWN STEP\t" + line for line in WRAPPED_LOG.splitlines())
        captured = "\n".join(line.split(" ", 1)[1] for line in WRAPPED_LOG.splitlines())
        for log in (WRAPPED_LOG, decorated, captured):
            self.assertEqual(expected, durations.parse_durations(log))

    def test_an_unfinished_result_does_not_absorb_later_output(self):
        interrupted, continuation, _ = WRAPPED_LOG.splitlines()
        for unrelated in ("✔ Test run with 9 tests in 4 suites passed after 17.000 seconds.",
                          "App diagnostic passed after 9.000 seconds.",
                          "Xcode output between the interrupted line and its continuation"):
            self.assertEqual([("other()", 0.315)], durations.parse_durations("\n".join(
                (interrupted, unrelated, continuation, "✔ Test other() passed after 0.315 seconds."))))


class ReportTests(Workspace):
    def test_the_slowest_tests_are_printed_and_summarized(self):
        self.write_log()
        result = self.run_report("--label", "package", "--top", "3")
        self.assertEqual(0, result.returncode, result.stderr)
        lines = result.stdout.splitlines()
        self.assertEqual("7 tests, sum of durations %.1f s" % SUM, lines[0])
        self.assertEqual(["everyOtherState(state:)", "UploadFeatureTests.RunnerTests testTwo", "aFailingCase()"],
                         [line.strip().split("  ", 1)[1] for line in lines[1:4]])
        self.assertEqual(4, len(lines))
        summary = self.summary.read_text(encoding="utf-8")
        self.assertIn("### Slowest tests: package", summary)
        self.assertIn("| 4.000 | `everyOtherState(state:)` |", summary)

    def test_the_default_is_the_ten_slowest(self):
        self.write_log("\n".join("Test Case '-[S test%d]' passed (%d.0 seconds)." % (n, n) for n in range(1, 16)))
        result = self.run_report("--label", "package")
        self.assertEqual(11, len(result.stdout.splitlines()))
        self.assertIn("15.000 s  S test15", result.stdout)
        self.assertNotIn("S test5\n", result.stdout)

    def test_a_log_without_a_duration_is_an_error_not_a_pass(self):
        self.write_log("Build complete!\n")
        result = self.run_report("--label", "package", "--check")
        self.assertEqual(2, result.returncode)
        self.assertIn("no test duration line", result.stderr)

    def test_a_pipe_in_a_name_does_not_break_the_summary_table(self):
        self.write_log("Test Case '-[S test|odd]' passed (1.0 seconds).")
        self.run_report("--label", "package")
        self.assertIn("`S test\\|odd`", self.summary.read_text(encoding="utf-8"))

    def test_ui_report_names_unmatched_alerts_without_copying_dialog_text_or_changing_results(self):
        prefix = "2026-12-12T19:22:15.4403210Z "
        missed = "Failed to construct element query matching interruption. Interrupting element Alert"
        photos = f"    t =     9.00s {missed}, identifier: 'kTCCServicePhotos-staged-alert', private details"
        self.write_log("\n".join([
            photos,  # outside a test
            "Test Case '-[Example.Library testPhoto]' started.",
            photos, photos,
            "Test Case '-[Example.Library testPhoto]' failed (19.9 seconds).",
            "Test Case '-[Example.Library testPhoto]' started.",
            "Test Case '-[Example.Library testPhoto]' passed (7.4 seconds).",
            "Test Case '-[Example.Library testHandled]' started.",
            '    t =    11.58s Invoking UI interruption monitors for "kTCCServicePhotos-staged-alert" Alert',
            "Test Case '-[Example.Library testHandled]' passed (12.0 seconds).",
            "Test Case '-[Example.Library testOther]' started.",
            f"    t =     3.40s {missed}, identifier: 'private label'",
            "Test Case '-[Example.Library testOther]' failed (6.0 seconds).",
        ]))
        raw = self.log.read_text()
        for timestamp in ("", prefix):
            with self.subTest(prefix=timestamp):
                self.write_log("\n".join(timestamp + line for line in raw.splitlines()))
                self.summary.write_text("")
                result = self.run_report("--label", "iOS", "--ui")
                self.assertEqual(0, result.returncode, result.stderr)
                report = self.summary.read_text()
                self.assertIn("4 timed attempts", report)
                self.assertIn("Passed after a failure", report)
                self.assertEqual(1, report.count("`Example.Library testPhoto` (Photos access)"))
                self.assertIn("`Example.Library testOther` (system alert)", report)
                self.assertNotIn("`Example.Library testHandled` (", report)
                self.assertNotIn("private", report + result.stdout)

    def test_ui_report_warns_when_a_passing_test_spends_time_waiting_for_animations(self):
        notice = "App animations complete notification not received, will attempt to continue."
        self.write_log("\n".join([
            "Test Case '-[Search.Suggestions testHint]' started.",
            "    t =    13.92s     Wait for private-app-id to idle",
            f"    t =    73.96s {notice}",
            "    t =    75.03s     Wait for private-app-id to idle",
            f"    t =   135.07s {notice}",
            "Test Case '-[Search.Suggestions testHint]' passed (136.112 seconds).",
        ]))
        result = self.run_report("--label", "iOS", "--ui")
        self.assertEqual(0, result.returncode, result.stderr)
        warnings = [line for line in result.stdout.splitlines() if line.startswith("::warning")]
        self.assertEqual(1, len(warnings))
        self.assertIn("120.08 s", warnings[0])
        self.assertIn("Search.Suggestions testHint", self.summary.read_text())
        self.assertNotIn("private-app-id", result.stdout + self.summary.read_text())
        self.assertNotIn("retry", result.stdout)
        self.assertNotIn("::warning", self.run_report("--label", "package").stdout)

    def test_ui_report_shows_repeated_queries_without_naming_the_element_or_failing_the_test(self):
        existence = 'Checking existence of `"private photo" Button`'
        lookup = 'Get all elements bound by index for: private alert'

        def attempts(name, checks):
            return [f"Test Case '-[Example.Backup {name}]' started.",
                    *(f"    t = {t:.2f}s {step}" for t, step in checks),
                    f"Test Case '-[Example.Backup {name}]' passed (75.000 seconds)."]

        queries = [(t, existence) for t in (1, 8, 16, 23, 31)]
        observed = [(t, step) for t, _ in queries for step in
                    ("Checking `Expect predicate `exists == 0` for object private", existence,
                     "Capturing element debug description")]
        self.write_log("\n".join([
            *attempts("testMissing", observed),
            *attempts("testHidden", [(t, lookup) for t in range(1, 47)]),
            *attempts("testTapped", queries[:3] + [(18, "Tap private")] + queries[3:]),
            *attempts("testChanged", queries[:3] + [(24, lookup)] + queries[3:]),
            *attempts("testBrief", [(t, lookup) for t in range(30)]),
            *attempts("testOnce", [(1, lookup), (45, lookup)]),
            *attempts("testFirst", queries[:3]),
            *attempts("testSecond", queries[3:]),
        ]))
        result = self.run_report("--label", "iOS", "--ui")
        self.assertEqual(0, result.returncode, result.stderr)
        report = self.summary.read_text()
        self.assertIn("8 timed attempts", report)
        self.assertIn("::warning title=Repeated UI queries::", result.stdout)
        self.assertNotIn("private", result.stdout + report)
        repeated = report.split("Longest run of repeated queries")[-1]
        self.assertIn("testMissing` (30.00 s)", repeated)
        self.assertIn("testHidden` (45.00 s)", repeated)
        self.assertEqual(2, repeated.count("Example.Backup"))
        self.assertNotIn("::warning", self.run_report("--label", "package").stdout)

    def test_ui_report_separates_retries_and_observed_idle_gaps_from_test_counts(self):
        wait = "Wait for at.oncloud.encryptedmemories to idle"
        notice = "App animations complete notification not received, will attempt to continue."
        self.write_log("\n".join([
            "Test Case '-[Photo.Menu testOpen]' started (Iteration 1 of 2).",
            f"    t =    22.76s     {wait}",
            f"    t =    82.80s {notice}",
            "Test Case '-[Photo.Menu testOpen]' failed (83.101 seconds).",
            "Test Case '-[Photo.Menu testOpen]' started (Iteration 2 of 2).",
            f"    t =     0.20s {notice}",  # no corresponding idle wait
            "Test Case '-[Photo.Menu testOpen]' passed (8.100 seconds).",
            "Test Case '-[Photo.Edit testOpen]' started.",
            f"    t =     1.00s {wait}",
            "    t =     2.00s Tap Button",
            f"    t =    62.00s {notice}",  # intervening activity
            "Test Case '-[Photo.Edit testOpen]' failed (63.000 seconds).",
        ]))
        result = self.run_report("--label", "iOS", "--ui")
        self.assertEqual(0, result.returncode, result.stderr)
        report = self.summary.read_text()
        self.assertIn("3 timed attempts", report)
        self.assertIn("1 measured idle wait", report)
        self.assertIn("60.04 s", report)
        self.assertIn("Passed after a failure", report)
        self.assertIn("Photo.Menu testOpen", report.split("Passed after a failure")[-1])
        self.assertNotIn("Photo.Edit testOpen", report.split("Passed after a failure")[-1])
        self.assertIn("::warning", result.stdout)


class RatchetTests(Workspace):
    def check(self, seconds, **extra):
        self.write_log()
        self.write_baseline({"version": 1, "tolerance_percent": 10, "logs": {"package": {"seconds": seconds}}, **extra})
        return self.run_report("--label", "package", "--baseline", str(self.baseline), "--check")

    def test_no_baseline_file_passes_and_says_so(self):
        self.write_log()
        result = self.run_report("--label", "package", "--baseline", str(self.root / "missing.json"), "--check")
        self.assertEqual(0, result.returncode)
        self.assertIn("No baseline for 'package'", result.stdout)

    def test_an_empty_baseline_passes(self):
        self.write_log()
        for data in ({}, {"logs": {}}, {"logs": {"package": {"seconds": 0}}}, {"logs": {"package": {"seconds": None}}},
                     {"logs": {"package": {"seconds": True}}}, {"logs": {"package": {"seconds": "fast"}}},
                     {"logs": {"other": {"seconds": 1}}}):
            self.write_baseline(data)
            result = self.run_report("--label", "package", "--baseline", str(self.baseline), "--check")
            self.assertEqual(0, result.returncode, data)
            self.assertIn("No baseline", result.stdout, data)

    def test_a_sum_within_ten_percent_passes(self):
        result = self.check(SUM / 1.099)
        self.assertEqual(0, result.returncode, result.stdout)
        self.assertIn("stay within the limit", result.stdout)

    def test_a_sum_more_than_ten_percent_over_the_baseline_fails(self):
        result = self.check(SUM / 1.11)
        self.assertEqual(1, result.returncode)
        self.assertIn("grew too much", result.stdout)
        self.assertIn("::warning title=Test duration ratchet::", result.stdout)
        self.assertIn("**The test durations of 'package' grew too much", self.summary.read_text(encoding="utf-8"))

    def test_a_faster_run_passes(self):
        self.assertEqual(0, self.check(SUM * 3).returncode)

    def test_the_tolerance_comes_from_the_baseline_file(self):
        self.assertEqual(0, self.check(SUM / 1.4, tolerance_percent=50).returncode)
        self.assertEqual(1, self.check(SUM / 1.6, tolerance_percent=50).returncode)

    def test_each_label_has_its_own_baseline(self):
        self.write_log()
        self.write_baseline({"logs": {"package": {"seconds": 1.0}, "ios": {"seconds": 1000.0}}})
        self.assertEqual(0, self.run_report("--label", "ios", "--baseline", str(self.baseline), "--check").returncode)
        self.assertEqual(1, self.run_report("--label", "package", "--baseline", str(self.baseline), "--check").returncode)

    def test_a_baseline_without_the_logs_object_is_refused(self):
        self.write_log()
        self.write_baseline({"logs": []})
        result = self.run_report("--label", "package", "--baseline", str(self.baseline), "--check")
        self.assertNotEqual(0, result.returncode)

    def test_the_checked_in_baseline_has_the_documented_shape(self):
        data = json.loads((HERE.parent / "test-duration-baseline.json").read_text(encoding="utf-8"))
        self.assertEqual(1, data["version"])
        self.assertEqual(10, data["tolerance_percent"])
        for label in ("package", "ios"):
            self.assertGreater(data["logs"][label]["seconds"], 0)
            self.assertGreater(data["logs"][label]["tests"], 0)


class UpdateBaselineTests(Workspace):
    def test_the_update_sets_one_label_and_keeps_the_rest(self):
        self.write_log()
        self.write_baseline({"version": 1, "tolerance_percent": 15, "logs": {"ios": {"seconds": 500.0, "tests": 9}}})
        result = self.run_report("--label", "package", "--baseline", str(self.baseline), "--update-baseline")
        self.assertEqual(0, result.returncode, result.stderr)
        data = json.loads(self.baseline.read_text(encoding="utf-8"))
        self.assertEqual({"seconds": round(SUM, 1), "tests": 7}, data["logs"]["package"])
        self.assertEqual({"seconds": 500.0, "tests": 9}, data["logs"]["ios"])
        self.assertEqual(15, data["tolerance_percent"])
        self.assertTrue(self.baseline.read_text(encoding="utf-8").endswith("}\n"))

    def test_the_update_creates_the_file(self):
        self.write_log()
        result = self.run_report("--label", "package", "--baseline", str(self.baseline), "--update-baseline")
        self.assertEqual(0, result.returncode)
        data = json.loads(self.baseline.read_text(encoding="utf-8"))
        self.assertEqual(10, data["tolerance_percent"])
        self.assertEqual(7, data["logs"]["package"]["tests"])

    def test_an_update_from_a_log_without_tests_changes_nothing(self):
        self.write_log("nothing\n")
        self.write_baseline({"logs": {"package": {"seconds": 5.0}}})
        before = self.baseline.read_text(encoding="utf-8")
        result = self.run_report("--label", "package", "--baseline", str(self.baseline), "--update-baseline")
        self.assertEqual(2, result.returncode)
        self.assertEqual(before, self.baseline.read_text(encoding="utf-8"))

    def test_the_update_needs_a_baseline_path(self):
        self.write_log()
        self.assertNotEqual(0, self.run_report("--label", "package", "--update-baseline").returncode)


class CaptureTests(Workspace):
    def capture(self, *command):
        return subprocess.run(["bash", str(CAPTURE), str(self.log), *command], capture_output=True, text=True)

    def test_the_output_reaches_the_log_and_the_caller(self):
        result = self.capture("bash", "-c", "echo out; echo err >&2")
        self.assertEqual(0, result.returncode)
        self.assertEqual({"out", "err"}, set(result.stdout.split()))
        self.assertEqual({"out", "err"}, set(self.log.read_text(encoding="utf-8").split()))

    def test_the_exit_status_of_the_command_is_kept(self):
        for status in (0, 1, 70):
            self.assertEqual(status, self.capture("bash", "-c", "echo x; exit %d" % status).returncode)

    def test_a_missing_command_fails_the_step(self):
        self.assertNotEqual(0, self.capture("definitely-not-a-command-for-this-test").returncode)

    def test_a_call_without_a_command_is_a_usage_error(self):
        result = subprocess.run(["bash", str(CAPTURE), str(self.log)], capture_output=True, text=True)
        self.assertEqual(64, result.returncode)

    def test_the_script_is_executable(self):
        self.assertTrue(os.access(CAPTURE, os.X_OK))
        self.assertTrue(os.access(SCRIPT, os.X_OK))


if __name__ == "__main__":
    unittest.main()
