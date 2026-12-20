"""Tests for check_test_rules.py, the check of the lines that a pull request adds to Swift test files."""
import contextlib
import importlib.util
import io
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent / "check_test_rules.py"
spec = importlib.util.spec_from_file_location("check_test_rules", SCRIPT)
rules = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rules)

TEST_FILE = "Packages/EncryptedMemoriesKit/Tests/SampleTests/SampleTests.swift"
UI_TEST_FILE = "iOSUITests/SampleUITests.swift"
SOURCE_FILE = "Packages/EncryptedMemoriesKit/Sources/Sample/Sample.swift"
LONG_REASON = "the stub blocks until cancelled"


def diff_of(path, added, removed=()):
    """A zero-context unified diff that adds `added` lines from line 10 on and removes `removed` lines."""
    body = ["--- a/%s" % path, "+++ b/%s" % path,
            "@@ -10,%d +10,%d @@" % (len(removed), len(added))]
    body += ["-" + line for line in removed] + ["+" + line for line in added]
    return "diff --git a/%s b/%s\n%s\n" % (path, path, "\n".join(body))


def run_check(diff, *extra):
    """Run main() on a diff text. Return (exit code, output)."""
    with tempfile.TemporaryDirectory() as directory:
        diff_path = os.path.join(directory, "change.diff")
        with open(diff_path, "w", encoding="utf-8") as handle:
            handle.write(diff)
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = rules.main(["--diff-file", diff_path, *extra])
    return code, output.getvalue()


def rule_ids(path, added, removed=()):
    pool = rules.Counter(line.strip() for line in removed if line.strip())
    violations, _ = rules.check_added_lines(path, dict(enumerate(added, start=10)), pool)
    return [violation[2] for violation in violations]


class RuleTests(unittest.TestCase):
    def test_raw_swift_strings_cannot_hide_active_test_additions_or_removals(self):
        lines = ['let value = #"example "/*"#'] + [f"func testActive{i}() {{}}" for i in range(26)]
        for plus, minus, count in ((lines, [], (26, 0)), ([], lines, (0, 26))):
            with self.subTest(count=count):
                files = rules.parse_diff(diff_of(TEST_FILE, plus, minus))
                self.assertEqual(count, rules.count_tests(files, {}, {}))

    def test_disappearance_comparison_requires_the_helper_in_either_operand_order(self):
        for arguments in ("true, row.waitForNonExistence(timeout: 3)", "row.waitForNonExistence(timeout: 3), true"):
            self.assertEqual(["hosted-state-wait"], rule_ids(UI_TEST_FILE, [f"XCTAssertEqual({arguments})"]))

    def test_a_sleep_on_a_real_clock_is_flagged(self):
        for line in ("try await Task.sleep(for: .milliseconds(5))", "Thread.sleep(forTimeInterval: 0.03)",
                     "usleep(1000)", "sleep(1)", "try? await Task.sleep(nanoseconds: 5)"):
            self.assertEqual(["real-clock-sleep"], rule_ids(TEST_FILE, [line]), line)

    def test_an_injected_clock_and_the_word_sleep_elsewhere_are_not_flagged(self):
        for line in ("await clock.advance(by: .seconds(30))", "let sleeper = Sleeper()", "func sleep(for: Duration) {}",
                     "XCTAssertEqual(state, .sleeping)", 'let text = "Task.sleep is not allowed"',
                     "try await sleep(until: now + duration)", "func sleep(for seconds: TimeInterval) async throws {",
                     "let wait = await readiness.wait(for: reference, timeout: .seconds(2))",
                     "while clock.now < deadline { await clock.advance(by: .seconds(1)) }",
                     "// Task.sleep would make this test slow", "let hasSleep = true"):
            self.assertEqual([], rule_ids(TEST_FILE, [line]), line)

    def test_an_expectation_wait_with_a_timeout_is_flagged(self):
        for line in ("await fulfillment(of: [done], timeout: 2)", "waitForExpectations(timeout: 1)",
                     "let result = XCTWaiter().wait(for: [done], timeout: 1)", "group.wait(timeout: .now() + 2)",
                     "_ = semaphore.wait(timeout: .now() + 5)", "let result = waiter.wait(for: [a, b], timeout: 1)",
                     "XCTAssertTrue(button.waitForExistence(timeout: 3))"):
            self.assertEqual(["wait-with-timeout"], rule_ids(TEST_FILE, [line]), line)

    def test_wrapped_expectation_waits_follow_the_same_rules_as_one_line_calls(self):
        for code in ("await fulfillment(\n  of: [ready], timeout: 1)", "wait(\nfor: [work], timeout: 5)",
                     "group.wait(\n timeout: .now() + 1)", "let found = button.waitForExistence\n (timeout: 2)"):
            with self.subTest(code=code):
                self.assertEqual(["wait-with-timeout"], rule_ids(TEST_FILE, code.splitlines()))
        self.assertEqual([], rule_ids(TEST_FILE, ["try await gate.wait(", "    for: token, timeout: .seconds(2))"]))

    def test_a_ui_test_that_finds_an_element_by_its_visible_text_is_flagged_when_the_app_gives_it_an_identifier(self):
        # The settings button of the library carries the identifier library.settings next to its localized label.
        for line in ('let settings = app.buttons["Proton Account and Settings"]',
                     'app.buttons["Proton-Konto und Einstellungen"].tap()'):
            self.assertEqual(["copied-ui-text"], rule_ids(UI_TEST_FILE, [line]), line)
        code, output = run_check(diff_of(UI_TEST_FILE, ['app.buttons["Proton Account and Settings"].tap()']))
        self.assertEqual(1, code)
        self.assertIn("library.settings", output)
        for line in ('let settings = app.buttons["library.settings"]', 'XCTAssertTrue(app.buttons["Done"].exists)',
                     '// app.buttons["Proton Account and Settings"] moved to the identifier',
                     'XCTAssertEqual(label, "Proton Account and Settings")'):
            self.assertEqual([], rule_ids(UI_TEST_FILE, [line]), line)

    def test_the_visible_text_check_covers_neither_other_test_targets_nor_the_upgrade_journey_of_old_releases(self):
        line = 'app.buttons["Proton Account and Settings"].tap()'
        self.assertEqual([], rule_ids(TEST_FILE, [line]))
        self.assertEqual([], rule_ids("scripts/upgrade-test/UITests/UpgradeJourneyUITests.swift", [line]))
        marked = ['// test-rule-exception: the release under test has no identifier yet', line]
        self.assertEqual([], rule_ids(UI_TEST_FILE, marked))

    def test_required_dismissal_uses_the_hosted_disappearance_wait(self):
        for assertion in ("XCTAssertTrue(button.waitForNonExistence(timeout: 3))",
                          "XCTAssertEqual(button.waitForNonExistence(timeout: 3), true)",
                          "guard button.waitForNonExistence(timeout: 3) else { XCTFail() }"):
            with self.subTest(assertion=assertion):
                self.assertEqual(["hosted-state-wait"], rule_ids(UI_TEST_FILE, [assertion]))
        self.assertEqual([], rule_ids(UI_TEST_FILE, ["XCTAssertTrue(button.waitForHostedDisappearance())"]))

    def test_element_waits_stay_available_for_ui_probes_and_installed_release_tests(self):
        line = "XCTAssertTrue(app.buttons[\"Done\"].waitForExistence(timeout: 5))"
        self.assertEqual([], rule_ids("scripts/upgrade-test/UITests/UpgradeJourneyUITests.swift", [line]))
        self.assertEqual([], rule_ids(UI_TEST_FILE, [line.replace("XCTAssertTrue", "XCTAssertFalse")]))
        self.assertEqual(["wait-with-timeout"], rule_ids(UI_TEST_FILE, ["await fulfillment(of: [e], timeout: 5)"]))
        self.assertEqual(["real-clock-sleep"], rule_ids(UI_TEST_FILE, ["Thread.sleep(forTimeInterval: 1)"]))

    def test_new_fixed_delays_are_rejected_even_when_the_call_wraps(self):
        for code in ("Task<Never, Never>.sleep(nanoseconds: n)", "try await Task\n    .sleep(for: .seconds(2))",
                     "Thread /* UI */.sleep(\nforTimeInterval: t)", "Darwin.sleep(n)", "Glibc.usleep(200_000)",
                     "sleep(delay)", "sleep(UInt32(seconds))",
                     "RunLoop.current.run(until: Date().addingTimeInterval(1.5))",
                     "RunLoop.main.run(\nuntil: end)", "DispatchQueue.main.asyncAfter(deadline: .now() + 1) {}",
                     "Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { _ in done() }"):
            with self.subTest(code=code):
                self.assertIn("real-clock-sleep", rule_ids(UI_TEST_FILE, code.splitlines()))
        for code in ("try await clock.sleep(for: .seconds(1))", "try await injected.sleep(until: instant)",
                     "let s = \"RunLoop.current.run(until: end)\"", "// Task.sleep(nanoseconds: 5)",
                     "DispatchQueue.main.async { done() }", "func sleep(_ seconds: UInt32) {}",
                     "try await sleep(delay)", "try await sleep(until: instant)", "sleep(for: duration)"):
            self.assertEqual([], rule_ids(TEST_FILE, [code]), code)

    def test_assertions_wait_for_the_shared_limit_and_only_short_absence_probes_can_exhaust_it(self):
        for code in ('XCTAssertTrue(app.buttons["Add"].firstMatch.waitForExistence(timeout: 5))',
                     'XCTAssertTrue(\n  app.staticTexts["Done"].waitForExistence(\n    timeout: 90), "done")',
                     "XCTAssertTrue(done.waitForHostedExistence(timeout: 5))",
                     "XCTAssertFalse(!photo.waitForExistence(timeout: 300))",
                     "XCTAssertEqual(photo.waitForExistence(timeout: 3), true)",
                     "XCTAssertNotEqual(photo.waitForExistence(timeout: 3), false)",
                     'XCTAssertTrue(section("Reasons").waitForExistence(timeout: 10))',
                     "let ready = button.waitForExistence(timeout: 5)\nXCTAssertTrue(ready)",
                     "let ready = button.waitForExistence(timeout: 5)\n#require(ready)",
                     "let ready = button.waitForExistence(timeout: 5)\ntry #require(ready)",
                     'guard button.waitForExistence(timeout: 3) else { XCTFail("Missing"); return }'):
            with self.subTest(code=code):
                self.assertEqual(["hosted-state-wait"], rule_ids(UI_TEST_FILE, code.splitlines()))
        for code in ("XCTAssertFalse(button.waitForHostedExistence())",
                     "XCTAssertFalse(keyboard.waitForHostedDisappearance())",
                     "let gone = field.waitForHostedDisappearance()\nXCTAssertFalse(gone)",
                     "XCTAssertEqual(photo.waitForHostedExistence(), false)",
                     "XCTAssertNotEqual(photo.waitForExistence(timeout: 60), true)",
                     "XCTAssertTrue(!row.waitForExistence(timeout: hostedUIWaitLimit))",
                     "XCTAssertFalse(row.waitForNonExistence(timeout: 60))",
                     "XCTAssertFalse(button.waitForHostedExistence(timeout: 120.0))",
                     "XCTAssertEqual(row.waitUntilGone(timeout: 60), .timedOut)"):
            self.assertEqual(["long-absence-wait"], rule_ids(UI_TEST_FILE, [code]), code)
        for code in ("XCTAssertTrue(button.waitForHostedExistence())",
                     "XCTAssertTrue(keyboard.waitForHostedDisappearance())",
                     "XCTAssertTrue(button.waitForHostedExistence(timeout: XCUIApplication.dialogWaitTimeout))",
                     "XCTAssertTrue(button.waitForHostedExistence(timeout: hostedUIWaitLimit))",
                     "guard button.waitForExistence(timeout: 3) else { continue }",
                     "let ready = button.waitForExistence(timeout: 5)\nXCTAssertFalse(ready)",
                     "let ready = button.waitForExistence(timeout: 5)\nXCTAssertTrue(anotherValue)",
                     "XCTAssertTrue(button.waitForHostedDisappearance())",
                     "XCTAssertFalse(button.waitForExistence(timeout: 3))",
                     "XCTAssertEqual(photo.waitForExistence(timeout: 3), false)",
                     "XCTAssertNotEqual(photo.waitForHostedExistence(), false)",
                     "XCTAssertTrue(!button.waitForHostedExistence(timeout: 5))",
                     "if other.waitForExistence(timeout: 2) { other.tap() }",
                     "XCTAssertTrue(a.exists || b.waitForExistence(timeout: 2))",
                     "XCTAssertTrue(a.waitForExistence(timeout: 2) || b.exists)"):
            self.assertEqual([], rule_ids(UI_TEST_FILE, code.splitlines()), code)

    def test_hosted_app_tests_keep_the_shared_limits_and_can_check_a_brief_absence(self):
        app = "iOSTests/AppTests.swift"
        for code in ("@Test(.timeLimit(.minutes(1))) func opens() {}",
                     '@Test("Ready (quick)",\n    .timeLimit(.minutes(1))) func opens() {}',
                     "let ready = await yieldUntil(timeout: .seconds(2)) { visible }\ntry #require(ready)",
                     "let ready = try await pollUntil(timeout: .seconds(2), every: .milliseconds(50)) {\n"
                     "    await store.ready\n}\nXCTAssertTrue(ready)",
                     "guard try await pollUntil(timeout: .seconds(2), isReady) else { XCTFail(); return }",
                     "#expect(await yieldUntil(timeout: .milliseconds(50)) { loaded })",
                     "try #require(try await pollUntil(\n  timeout: .seconds(2)) { visible })"):
            with self.subTest(code=code):
                self.assertEqual(["hosted-state-wait"], rule_ids(app, code.splitlines()), code)
                self.assertEqual([], rule_ids(TEST_FILE, code.splitlines()), code)
        for code in ("@Test(.hostedTimeLimit) func opens() {}", "#expect(await yieldUntil { loaded })",
                     "let again = await yieldUntil(timeout: .seconds(1)) { loadedAgain }\n#expect(!again)",
                     "let again = await yieldUntil(timeout: .seconds(1)) { loadedAgain }\n#expect(other)",
                     "guard await yieldUntil(timeout: .seconds(1), isReady) else { return }",
                     "#expect(!(await yieldUntil(timeout: .seconds(1)) { recovered }))",
                     "let extra = await yieldUntil(timeout: .seconds(1)) { loadedAgain }"):
            self.assertEqual([], rule_ids(app, code.splitlines()), code)

    def test_a_fixed_number_of_empty_yields_is_a_delay_but_a_synchronization_is_not(self):
        for code in ("for _ in 0..<50 { await Task.yield() }", "for _ in 1...8 {\n    await Task.yield()\n}"):
            self.assertEqual(["fixed-yields"], rule_ids(TEST_FILE, code.splitlines()))
        for code in ("await Task.yield()", "for _ in 0..<5 { if ready { return }; await Task.yield() }",
                     "for item in items { await driver.process(item); await Task.yield() }"):
            self.assertEqual([], rule_ids(TEST_FILE, [code]), code)

    def test_wrapped_wait_reports_its_added_line_once_and_respects_moves_gaps_and_real_comments(self):
        lines = ["XCTAssertTrue(", '    app.buttons["Save"].waitForExistence(timeout: 3))']
        code, output = run_check(diff_of(UI_TEST_FILE, lines))
        self.assertEqual(1, code)
        self.assertIn(f"{UI_TEST_FILE}:11: [hosted-state-wait]", output)
        self.assertEqual([], rule_ids(UI_TEST_FILE, lines, removed=lines))
        self.assertEqual(["hosted-state-wait"], rule_ids(UI_TEST_FILE, lines + lines, removed=lines))
        self.assertFalse(rules.check_added_lines(UI_TEST_FILE, {10: lines[0], 24: lines[1]})[0])
        exception = "// test-rule-exception: " + LONG_REASON
        self.assertEqual([], rule_ids(UI_TEST_FILE, [lines[0], exception, lines[1]]))
        disguised = 'let text = "' + exception + '"; Thread.sleep(forTimeInterval: 1)'
        self.assertEqual(["real-clock-sleep"], rule_ids(UI_TEST_FILE, [disguised]))
        self.assertEqual(["real-clock-sleep"], rule_ids(TEST_FILE, ["/* " + exception + " */ usleep(1)"]))
        self.assertEqual([], rule_ids(TEST_FILE, ['let example = #"""', "Task.sleep(for: .seconds(1))", '"""#']))
        self.assertEqual([], rule_ids(TEST_FILE, ["/* outer /* inner */", "RunLoop.main.run(until: end) */"]))
        self.assertEqual(["real-clock-sleep"], rule_ids(TEST_FILE, ['let example = """', '""" ; usleep(1)']))

        # A new timeout must still count when the call above it moved.
        wrapped = ["XCTAssertTrue(row.waitForExistence(", "   timeout: 2))"]
        self.assertEqual(["hosted-state-wait"], rule_ids(UI_TEST_FILE, wrapped, removed=wrapped[:1]))
        self.assertEqual(["real-clock-sleep"], rule_ids(TEST_FILE, ["try await Task", ".sleep(for: .seconds(1))"],
                                                       removed=["try await Task"]))

    def test_elapsed_real_time_is_flagged(self):
        for line in ("let started = ContinuousClock.now", "let clock = SuspendingClock()",
                     "XCTAssertLessThan(Date().timeIntervalSince(start), 1)", "let elapsed = -start.timeIntervalSinceNow",
                     "let t = DispatchTime.now()", "now: { ProcessInfo.processInfo.systemUptime },"):
            self.assertEqual(["real-clock-elapsed"], rule_ids(TEST_FILE, [line]), line)

    def test_a_timestamp_that_is_no_elapsed_assert_is_not_flagged(self):
        for line in ("let stamp = Date().timeIntervalSince1970", "let created = Date(timeIntervalSinceNow: -3600)",
                     "let now = Date()", "let day = Date(timeIntervalSince1970: 86_400)"):
            self.assertEqual([], rule_ids(TEST_FILE, [line]), line)

    def test_polling_until_a_deadline_is_flagged(self):
        flagged = rule_ids(TEST_FILE, ["while !done, ContinuousClock.now < deadline {"])
        self.assertIn("polling-deadline", flagged)
        self.assertIn("polling-deadline", rule_ids(TEST_FILE, ["while Date() < limit { await Task.yield() }"]))
        self.assertIn("polling-deadline", rule_ids(TEST_FILE, ["let deadline = Date().addingTimeInterval(5)"]))
        self.assertEqual([], rule_ids(TEST_FILE, ["while !queue.isEmpty { queue.removeFirst() }"]))
        self.assertEqual([], rule_ids(TEST_FILE, ["let deadline = DeletionDeadline(days: 30)"]))

    def test_a_measure_block_or_metric_is_flagged(self):
        for line in ("measure {", "self.measure(metrics: [XCTClockMetric()]) {", "measure(options: options) {"):
            self.assertIn("measure-block", rule_ids(TEST_FILE, [line]), line)
        self.assertEqual([], rule_ids(TEST_FILE, ["let width = label.measure(font)", "let measured = 4"]))

    def test_a_test_named_measure_performance_or_benchmark_is_flagged(self):
        for name in ("testPerformanceOfTheGrid", "testMeasureScroll", "testBenchmarkSearch"):
            self.assertEqual(["slow-test-name"], rule_ids(TEST_FILE, ["    func %s() {" % name]), name)
        self.assertEqual(["slow-test-name"], rule_ids(TEST_FILE, ["@Test", "func performanceOfTheGrid() {"]))
        self.assertEqual(["slow-test-name"], rule_ids(TEST_FILE, ['@Test("Performance of the grid")', "func grid() {"]))
        self.assertEqual([], rule_ids(TEST_FILE, ["    func testTheGridKeepsItsOrder() {"]))
        # A helper that is no test may carry the word.
        self.assertEqual([], rule_ids(TEST_FILE, ["    private func measureWidth() -> Int { 3 }"]))

    def test_pixel_and_text_recognition_are_flagged(self):
        for line in ("let request = VNRecognizeTextRequest()", "CVPixelBufferLockBaseAddress(buffer, .readOnly)",
                     "let bytes = CFDataGetBytePtr(data)", "let rep = NSBitmapImageRep(data: png)"):
            self.assertEqual(["pixel-or-ocr"], rule_ids(TEST_FILE, [line]), line)

    def test_a_loop_over_more_than_1000_items_is_flagged(self):
        for line in ("for index in 0..<5000 {", "for index in 1...1_001 {", "let rows = (0..<20_000).map { Row($0) }",
                     "let items = Array(repeating: item, count: 100_000)", "for value in stride(from: 0, to: 4000, by: 1) {"):
            self.assertEqual(["large-loop"], rule_ids(TEST_FILE, [line]), line)
        for line in ("for index in 0..<1000 {", "for index in 1...12 {", "let bytes = Data(repeating: 0, count: 4096)",
                     "let total = 50_000", "let range = 0..<5000", "XCTAssertEqual(rows.count, 5000)"):
            self.assertEqual([], rule_ids(TEST_FILE, [line]), line)

    def test_a_bare_xctest_wait_for_an_expectation_array_is_flagged(self):
        for line in ("wait(for: [e], timeout: 5)", "await wait(for: [done, other], timeout: 1)",
                     "self.wait(for: [e], timeout: 5)", "group.wait(wallTimeout: .now() + 5)"):
            self.assertEqual(["wait-with-timeout"], rule_ids(TEST_FILE, [line]), line)
        self.assertEqual([], rule_ids(TEST_FILE, ["let wait = await readiness.wait(for: id, timeout: .seconds(2))",
                                                  "wait(for: cellular, \"value == '1'\")", "func wait(for: [Int]) {}"]))

    def test_more_real_clock_spellings_are_flagged(self):
        self.assertEqual(["real-clock-elapsed"], rule_ids(TEST_FILE, ["let t = DispatchWallTime.now()"]))
        self.assertEqual(["real-clock-elapsed"],
                         rule_ids(TEST_FILE, ["XCTAssertLessThan(end.timeIntervalSince1970 - begin.timeIntervalSince1970, 1)"]))
        self.assertIn("polling-deadline", rule_ids(TEST_FILE, ["while !done, DispatchWallTime.now() < limit {"]))

    def test_a_date_constant_named_deadline_is_no_polling_loop(self):
        for line in ("let deadline = Date.distantPast", "let timeout = Date.distantFuture",
                     "let deadline = DeletionDeadline(days: 30)", "subject.refresh(deadline: Date.distantFuture)"):
            self.assertEqual([], rule_ids(TEST_FILE, [line]), line)
        self.assertIn("polling-deadline", rule_ids(TEST_FILE, ["let deadline = Date().addingTimeInterval(5)"]))
        self.assertIn("polling-deadline", rule_ids(TEST_FILE, ["let deadline = ContinuousClock.now + .seconds(5)"]))

    def test_more_large_loop_spellings_are_flagged(self):
        for line in ("for i in stride(from: 0, through: 5000, by: 1) {", "let a = [Int](repeating: 0, count: 5000)",
                     "let rows = [Row](repeating: row, count: 2_000)"):
            self.assertEqual(["large-loop"], rule_ids(TEST_FILE, [line]), line)
        self.assertEqual([], rule_ids(TEST_FILE, ["let a = [Int](repeating: 0, count: 1000)",
                                                  "for i in stride(from: 0, through: 999, by: 1) {"]))

    def test_literal_loops_use_iteration_counts(self):
        for line in ("for i in 0...1000 {", "for i in -1..<1000 {",
                     "for i in stride(from: 0, through: 1000, by: 1) {",
                     "for i in stride(from: 2_000, through: 0, by: -2) {"):
            self.assertEqual(["large-loop"], rule_ids(TEST_FILE, [line]), line)
        for line in ("for i in 999..<1002 {", "for i in 999...1998 {",
                     "for i in stride(from: 0, to: 2_000, by: 2) {",
                     "for i in stride(from: 2_000, to: 0, by: -2) {"):
            self.assertEqual([], rule_ids(TEST_FILE, [line]), line)

    def test_computed_range_endpoints_are_outside_the_literal_rule(self):
        for line in ("for i in 0..<2000 / 4 {", "for i in 0..<100 * 20 {",
                     "for i in lower + 100..<2000 {", "for i in lower-100..<2000 {",
                     "for i in 0..<2000.bitWidth {", "for i in 0x10..<2000 {"):
            self.assertEqual(0, rules.loop_size(line), line)
        self.assertEqual(2000, rules.loop_size("let rows = (0..<2000).map { $0 }"))
        self.assertEqual(2000, rules.loop_size("for i in 0..<2000 where i > 0 {"))

    def test_block_comments_hide_rule_words_and_code_after_them_counts(self):
        self.assertEqual([], rule_ids(TEST_FILE, ["let x = 1 /* Task.sleep */"]))
        self.assertEqual([], rule_ids(TEST_FILE, ["/*", " The old test used ContinuousClock and Task.sleep here.", " */"]))
        self.assertEqual(["real-clock-sleep"], rule_ids(TEST_FILE, ["/* note */ Thread.sleep(forTimeInterval: 1)"]))
        self.assertEqual(["real-clock-sleep"], rule_ids(TEST_FILE, ["/*", " text", " */ Thread.sleep(forTimeInterval: 1)"]))
        self.assertEqual(["real-clock-sleep"], rule_ids(TEST_FILE, ["/* closed */", "Thread.sleep(forTimeInterval: 1)"]))
        # A block comment does not carry over a gap between two hunks.
        found, _ = rules.check_added_lines(TEST_FILE, {10: "/* starts here", 20: "Thread.sleep(forTimeInterval: 1)"},
                                           rules.Counter())
        self.assertEqual(1, len(found))

    def test_a_line_that_the_diff_moves_is_not_new(self):
        sleep = "try await Task.sleep(for: .milliseconds(5))"
        self.assertEqual([], rule_ids(TEST_FILE, ["        " + sleep], removed=["    " + sleep]))
        # A copy of an old line is new: one removal excuses one addition.
        violations, _ = rules.check_added_lines(TEST_FILE, {10: sleep, 11: sleep}, rules.Counter([sleep]))
        self.assertEqual(1, len(violations))

    def test_a_good_unit_test_has_no_finding(self):
        added = ["    func testAFailedUploadKeepsTheRowForARetry() async throws {",
                 "        let clock = TestClock()", "        let runner = makeRunner(clock: clock)",
                 "        await runner.run()", "        await clock.advance(by: .seconds(30))",
                 "        XCTAssertEqual(runner.rows.map(\\.state), [.failed])", "    }"]
        self.assertEqual([], rule_ids(TEST_FILE, added))


class ExceptionTests(unittest.TestCase):
    def test_an_exception_on_the_same_line_is_honored_and_printed(self):
        line = "try await Task.sleep(for: .seconds(60)) // test-rule-exception: " + LONG_REASON
        code, output = run_check(diff_of(TEST_FILE, [line]))
        self.assertEqual(0, code)
        self.assertIn("%s:10: [real-clock-sleep] allowed by exception: %s" % (TEST_FILE, LONG_REASON), output)

    def test_an_exception_alone_on_the_line_above_is_honored(self):
        added = ["// test-rule-exception: " + LONG_REASON, "try await Task.sleep(for: .seconds(60))"]
        code, output = run_check(diff_of(TEST_FILE, added))
        self.assertEqual(0, code)
        self.assertIn("allowed by exception", output)

    def test_an_exception_covers_every_rule_of_its_line(self):
        added = ["// test-rule-exception: " + LONG_REASON, "let deadline = ContinuousClock.now + .seconds(5)"]
        code, output = run_check(diff_of(TEST_FILE, added))
        self.assertEqual(0, code)
        self.assertEqual(2, output.count("allowed by exception"))

    def test_a_short_reason_does_not_excuse_the_line(self):
        added = ["Thread.sleep(forTimeInterval: 1) // test-rule-exception: because"]
        code, output = run_check(diff_of(TEST_FILE, added))
        self.assertEqual(1, code)
        self.assertIn("The exception reason needs 20 characters.", output)
        self.assertNotIn("allowed by exception", output)

    def test_a_marker_after_code_on_the_line_above_covers_only_its_own_line(self):
        added = ["let first = 1 // test-rule-exception: " + LONG_REASON, "Thread.sleep(forTimeInterval: 1)"]
        code, _ = run_check(diff_of(TEST_FILE, added))
        self.assertEqual(1, code)

    def test_a_marker_two_lines_above_does_not_count(self):
        added = ["// test-rule-exception: " + LONG_REASON, "let gap = 1", "Thread.sleep(forTimeInterval: 1)"]
        code, _ = run_check(diff_of(TEST_FILE, added))
        self.assertEqual(1, code)


class ReportTests(unittest.TestCase):
    def test_the_report_names_file_line_and_rule(self):
        code, output = run_check(diff_of(TEST_FILE, ["let ok = 1", "Thread.sleep(forTimeInterval: 1)"]))
        self.assertEqual(1, code)
        self.assertIn("%s:11: [real-clock-sleep]" % TEST_FILE, output)
        self.assertIn("Thread.sleep(forTimeInterval: 1)", output)

    def test_only_swift_test_files_are_read(self):
        sleep = ["Thread.sleep(forTimeInterval: 1)"]
        for path in (SOURCE_FILE, "scripts/helper.sh", "Packages/EncryptedMemoriesKit/Sources/Tests.swift",
                     "Docs/Tests/notes.md"):
            self.assertEqual((0, True), (run_check(diff_of(path, sleep))[0], True), path)
        for path in (TEST_FILE, "iOSTests/A.swift", "macOSTests/A.swift", "Packages/X/Tests/TestSupport/A.swift"):
            self.assertEqual(1, run_check(diff_of(path, sleep))[0], path)

    def test_removed_lines_and_context_lines_are_never_flagged(self):
        diff = diff_of(TEST_FILE, ["let ok = 1"], removed=["Thread.sleep(forTimeInterval: 1)"])
        self.assertEqual(0, run_check(diff)[0])

    def test_a_line_that_moves_to_another_test_file_is_not_new(self):
        sleep = "try await Task.sleep(for: .milliseconds(5))"
        diff = diff_of(TEST_FILE, [sleep]) + diff_of("Packages/X/Tests/OtherTests/OtherTests.swift", [], removed=[sleep])
        self.assertEqual(0, run_check(diff)[0])
        diff = diff_of(TEST_FILE, [sleep, sleep]) + diff_of("Packages/X/Tests/OtherTests/OtherTests.swift", [], removed=[sleep])
        self.assertEqual(1, run_check(diff)[0])

    def test_a_removed_production_line_does_not_excuse_a_new_test_line(self):
        sleep = "try await Task.sleep(for: .milliseconds(5))"
        diff = diff_of(TEST_FILE, [sleep]) + diff_of(SOURCE_FILE, [], removed=[sleep])
        code, output = run_check(diff)
        self.assertEqual(1, code)
        self.assertIn("%s:10: [real-clock-sleep]" % TEST_FILE, output)
        renamed = diff_of(TEST_FILE, [sleep], removed=[sleep]).replace("--- a/" + TEST_FILE, "--- a/" + SOURCE_FILE)
        self.assertEqual(1, run_check(renamed)[0])

    def test_a_clean_diff_says_so_in_the_summary_file(self):
        with tempfile.TemporaryDirectory() as directory:
            summary = os.path.join(directory, "summary.md")
            os.environ["GITHUB_STEP_SUMMARY"] = summary
            try:
                run_check(diff_of(TEST_FILE, ["Thread.sleep(forTimeInterval: 1)"]))
            finally:
                del os.environ["GITHUB_STEP_SUMMARY"]
            text = pathlib.Path(summary).read_text(encoding="utf-8")
        self.assertIn("### Test rules", text)
        self.assertIn("`real-clock-sleep`", text)


class BudgetTests(unittest.TestCase):
    @staticmethod
    def diff_with_tests(count, prefix="testCase", style="xctest"):
        lines = []
        for index in range(count):
            if style == "xctest":
                lines += ["    func %s%d() {" % (prefix, index), "    }"]
            else:
                lines += ["    @Test", "    func %s%d() {" % (prefix, index), "    }"]
        return diff_of(TEST_FILE, lines)

    def test_block_comments_do_not_add_tests_to_the_budget(self):
        lines = ["/*", *[f"func testComment{index}() {{}}" for index in range(26)], "*/"]
        code, output = run_check(diff_of(TEST_FILE, lines), "--enforce-budget")
        self.assertEqual(0, code, output)
        self.assertIn("Tests added: 0, removed: 0", output)

    def test_the_count_is_printed(self):
        code, output = run_check(self.diff_with_tests(3))
        self.assertEqual(0, code)
        self.assertIn("Tests added: 3, removed: 0", output)

    def test_more_than_25_added_tests_need_the_label(self):
        code, output = run_check(self.diff_with_tests(26), "--enforce-budget", "--labels", '["maintenance","P2"]')
        self.assertEqual(1, code)
        self.assertIn("Tests added: 26", output)
        self.assertIn("test-budget", output)

    def test_25_added_tests_need_no_label(self):
        self.assertEqual(0, run_check(self.diff_with_tests(25), "--enforce-budget")[0])

    def test_the_label_lets_a_large_change_pass(self):
        code, _ = run_check(self.diff_with_tests(40), "--enforce-budget", "--labels", '["maintenance","test-budget"]')
        self.assertEqual(0, code)

    def test_the_budget_is_not_enforced_without_the_flag(self):
        code, output = run_check(self.diff_with_tests(40))
        self.assertEqual(0, code)
        self.assertIn("not enforced for this event", output)

    def test_a_swift_testing_attribute_and_its_function_count_once(self):
        code, output = run_check(self.diff_with_tests(26, prefix="aCaseThatHolds", style="swift-testing"),
                                 "--enforce-budget")
        self.assertEqual(1, code)
        self.assertIn("Tests added: 26", output)
        self.assertIn("Tests added: 25", run_check(self.diff_with_tests(25, prefix="aCaseThatHolds", style="swift-testing"))[1])

    def test_combined_swift_testing_attributes_count_once_and_xctest_helpers_are_excluded(self):
        swift_testing = [
            "    @MainActor @Test(arguments: [1, 2]) func testIsolated(_ value: Int) {}",
            "    @MainActor @Test",
            "    func testSplitDeclaration() {}",
            "    @MainActor @Test(.timeLimit(.minutes(1)),",
            "                     arguments: [.map, .duplicates])",
            "    func testWithTraits(_ value: PhotoFilter) async {}",
        ]
        xctest = [
            "    func testAsync() async throws {}",
            "    func testExplicitVoid() -> Void {}",
            "    func testHelper(_ input: Int) {}",
            "    func testResult() -> Bool { true }",
            "    private func testPrivateHelper() {}",
        ]
        for declarations, expected in ((swift_testing, 3), (xctest, 2)):
            code, output = run_check(diff_of(TEST_FILE, declarations))
            self.assertEqual(0, code)
            self.assertIn("Tests added: %d, removed: 0" % expected, output)

    def test_a_test_that_moves_between_files_is_not_added(self):
        diff = self.diff_with_tests(30) + diff_of("Packages/X/Tests/OtherTests/OtherTests.swift", [],
                                             removed=["    func testCase%d() {" % i for i in range(30)])
        code, output = run_check(diff, "--enforce-budget")
        self.assertEqual(0, code)
        self.assertIn("Tests added: 0, removed: 0", output)

    def test_removed_tests_are_counted(self):
        diff = diff_of(TEST_FILE, [], removed=["    func testOne() {", "    func testTwo() {"])
        self.assertIn("Tests added: 0, removed: 2", run_check(diff)[1])

    def test_a_helper_that_is_no_test_is_not_counted(self):
        diff = diff_of(TEST_FILE, ["    private func makeRunner() -> Runner {", "    func helperTest() {"])
        self.assertIn("Tests added: 0", run_check(diff)[1])

    def test_a_renamed_display_name_test_without_a_function_is_counted_by_its_line(self):
        found = rules.test_declarations({10: '@Test("Shows the title")', 11: "var x = 1"})
        self.assertEqual([(10, "Shows the title", "Shows the title")], found)


class GitTests(unittest.TestCase):
    """The check on a real repository: it reads BASE...HEAD and flags only lines that the branch adds."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.directory.name)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "commit.gpgsign", "false")

    def tearDown(self):
        self.directory.cleanup()

    def git(self, *args):
        result = subprocess.run(["git", *args], cwd=self.root, capture_output=True, text=True, check=True)
        return result.stdout.strip()

    def commit(self, text, message):
        path = self.root / TEST_FILE
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")

    def check(self, base, head, *extra):
        result = subprocess.run([sys.executable, str(SCRIPT), "--base", base, "--head", head, *extra],
                                cwd=self.root, capture_output=True, text=True)
        return result.returncode, result.stdout

    def test_an_existing_sleep_is_not_flagged_but_an_added_one_is(self):
        old = "final class SampleTests: XCTestCase {\n    func testOld() async throws {\n        try await Task.sleep(for: .seconds(1))\n    }\n}\n"
        base = self.commit(old, "base")
        unrelated = old.replace("}\n}\n", "}\n    func testNew() {\n        XCTAssertTrue(true)\n    }\n}\n")
        head = self.commit(unrelated, "adds a clean test")
        code, output = self.check(base, head)
        self.assertEqual(0, code, output)
        self.assertIn("Tests added: 1, removed: 0", output)
        flagged = unrelated.replace("XCTAssertTrue(true)", "Thread.sleep(forTimeInterval: 1)")
        head = self.commit(flagged, "adds a sleep")
        code, output = self.check(base, head)
        self.assertEqual(1, code)
        self.assertIn("%s:6: [real-clock-sleep]" % TEST_FILE, output)
        self.assertNotIn(":3:", output)

    def test_worktree_checks_tracked_staged_and_new_tests_without_touching_the_index(self):
        base = self.commit("func testOld() { usleep(1) }\n", "base")
        (self.root / TEST_FILE).write_text("func testOld() { usleep(1) }\nTask.sleep(for: .seconds(2))\n")
        new = self.root / "iOSUITests/New test.swift"
        new.parent.mkdir()
        new.write_text("XCTAssertTrue(photo.waitForExistence(timeout: 3))\n")
        staged = self.root / "iOSUITests/Staged.swift"
        staged.write_text("RunLoop.current.run(until: end)\n")
        self.git("add", str(staged))
        (self.root / ".gitignore").write_text("Ignored.swift\n")
        (new.parent / "Ignored.swift").write_text("Thread.sleep(forTimeInterval: 3)\n")
        before = self.git("status", "--porcelain")
        index = (self.root / ".git/index").read_bytes()
        code, output = self.check(base, "HEAD", "--worktree")
        self.assertEqual(1, code, output)
        self.assertIn(f"{TEST_FILE}:2: [real-clock-sleep]", output)
        self.assertIn("iOSUITests/New test.swift:1: [hosted-state-wait]", output)
        self.assertIn("iOSUITests/Staged.swift:1: [real-clock-sleep]", output)
        self.assertNotIn("Ignored.swift", output)
        self.assertNotIn(f"{TEST_FILE}:1:", output)
        self.assertEqual(index, (self.root / ".git/index").read_bytes())
        self.assertEqual(before, self.git("status", "--porcelain"))
        self.assertEqual(base, self.git("rev-parse", "HEAD"))

    def test_only_the_new_piece_of_a_wrapped_wait_is_subject_to_the_gate(self):
        test = self.root / "iOSUITests/New test.swift"
        test.parent.mkdir()
        text = ("func testExisting() {\n    Thread.sleep(forTimeInterval: 3)\n"
                "    XCTAssertTrue(\n        row.waitForHostedExistence())\n}\n")
        test.write_text(text)
        base = self.commit("struct NoTests {}\n", "base")
        test.write_text(text.replace("    XCTAssertTrue(", "    let x = true\n    XCTAssertTrue("))
        clean = self.commit("struct NoTests {}\n", "unrelated")
        self.assertEqual(0, self.check(base, clean)[0])
        test.write_text(text.replace("HostedExistence()", "Existence(timeout: 5)"))
        for result in (self.check(clean, "HEAD", "--worktree"), self.check(clean, self.commit("struct NoTests {}\n", "bad"))):
            code, output = result
            self.assertEqual(1, code, output)
            self.assertIn("iOSUITests/New test.swift:4: [hosted-state-wait]", output)
            self.assertNotIn("[real-clock-sleep]", output)

    def test_worktree_never_reads_an_untracked_test_symlink(self):
        base = self.commit("struct NoTests {}\n", "base")
        (self.root / "other").write_text("usleep(2) // Outside the test sources\n")
        (self.root / TEST_FILE).with_name("Link.swift").symlink_to(self.root / "other")
        result = subprocess.run([sys.executable, str(SCRIPT), "--worktree"], cwd=self.root, capture_output=True, text=True)
        self.assertNotEqual(0, result.returncode)
        self.assertIn("Link.swift", result.stderr)
        self.assertNotIn("Outside the test sources", result.stdout + result.stderr)
        self.assertEqual(base, self.git("rev-parse", "HEAD"))

    def test_a_pure_rename_of_a_file_with_an_old_violation_adds_no_line(self):
        old = "final class SampleTests: XCTestCase {\n    func testOld() {\n        Thread.sleep(forTimeInterval: 1)\n    }\n}\n"
        base = self.commit(old, "base")
        self.git("mv", TEST_FILE, TEST_FILE.replace("SampleTests.swift", "RenamedTests.swift"))
        self.git("commit", "-q", "-m", "rename")
        head = self.git("rev-parse", "HEAD")
        code, output = self.check(base, head)
        self.assertEqual(0, code, output)
        self.assertIn("Tests added: 0, removed: 0", output)
        # An edit in the renamed file is checked on its own lines only.
        path = self.root / TEST_FILE.replace("SampleTests.swift", "RenamedTests.swift")
        path.write_text(path.read_text().replace("    }\n}\n", "        usleep(10)\n    }\n}\n"), encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "rename and edit")
        code, output = self.check(base, self.git("rev-parse", "HEAD"))
        self.assertEqual(1, code)
        self.assertEqual(1, output.count("[real-clock-sleep]"))
        self.assertIn("RenamedTests.swift:4:", output)

    def test_a_branch_is_compared_with_its_merge_base(self):
        base = self.commit("final class SampleTests: XCTestCase {\n}\n", "base")
        self.git("checkout", "-q", "-b", "feature")
        head = self.commit("final class SampleTests: XCTestCase {\n    func testA() {}\n}\n", "feature")
        self.git("checkout", "-q", "main")
        self.commit("final class SampleTests: XCTestCase {\n    func testB() {}\n    func testC() {}\n}\n", "main moves on")
        main_tip = self.git("rev-parse", "main")
        code, output = self.check(main_tip, head)
        self.assertEqual(0, code, output)
        self.assertIn("Tests added: 1, removed: 0", output)
        self.assertEqual(base, self.git("merge-base", "main", "feature"))

    def test_without_a_usable_base_the_last_commit_is_checked(self):
        self.commit("final class SampleTests: XCTestCase {\n}\n", "first")
        head = self.commit("final class SampleTests: XCTestCase {\n    func testA() {\n        Thread.sleep(forTimeInterval: 1)\n    }\n}\n", "second")
        for base in ("", "0000000000000000000000000000000000000000"):
            code, output = self.check(base, head)
            self.assertEqual(1, code, base)
            self.assertIn("[real-clock-sleep]", output)

    def test_a_root_commit_without_a_base_is_checked(self):
        head = self.commit("final class SampleTests: XCTestCase {\n    func testA() {\n        usleep(10)\n    }\n}\n", "root")
        code, output = self.check("", head)
        self.assertEqual(1, code)
        self.assertIn("Tests added: 1", output)


if __name__ == "__main__":
    unittest.main()
