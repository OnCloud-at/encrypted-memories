import XCTest

final class MobilePagedBackupUITests: XCTestCase {
    func testLastPageIsReachableAndRow250KeepsItsDecisionAction() throws {
        let started = Date()
        continueAfterFailure = false
        let app = UITestApplication.make()
        app.launchArguments = [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesDeletedBackupFixture",
            "-EncryptedMemoriesDeletedBackupLargeFixture", "-EncryptedMemoriesProblemListSmoke",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
        defer { app.terminate() }
        app.openBackupScreen()
        XCTAssertTrue(app.openBackupProblemList())
        let list = app.descendants(matching: .any).matching(identifier: "backup.problemList.fixture").firstMatch
        assertLoaded("indexed=5000;resident=200", list: list)

        let decision = row(250, in: app)
        assertHittable(decision)
        decision.tap()
        XCTAssertTrue(
            app.buttons["backup.bulk.keepDeleted"].firstMatch.waitForHostedExistence(
                timeout: XCUIApplication.dialogWaitTimeout))
        XCTAssertTrue(app.buttons["backup.bulk.backUpAgain"].firstMatch.exists)
        // Keep Deleted leaves the photo in the group "Deleted in Proton", so Back Up Again takes the row out of the list.
        try app.tapDialogButton("backup.bulk.backUpAgain")
        let deleted = app.buttons["backup.issueSection.deletedInProton"]
        if deleted.waitForExistence(timeout: 4) { deleted.tap() }
        XCTAssertEqual(decision.waitUntilGone(timeout: 20), .completed)
        assertLoaded("indexed=4999;resident=200", list: list)

        let last = row(5_000, in: app)
        // A direct jump can land just before the final row.
        if !last.isHittable { list.swipeUp() }
        assertHittable(last)
        // The jump lands on estimated row heights; only the real end of the list proves the bar placement.
        let end = scrollToEnd(list, last: last)
        let area = app.otherElements["backup.problemList.actionArea"]
        XCTAssertTrue(area.exists, "The fixed action area must show at the end of the list")
        XCTAssertTrue(area.buttons["backup.bulk.backUpAgain"].exists, "The area must keep the bulk action")
        XCTAssertEqual(area.buttons["backup.bulk.backUpAgain"].label, "Back Up Again (4,999)")
        // The area frame starts at the bar background, which `isHittable` cannot see covering a row.
        let barTop = area.frame.minY
        XCTAssertLessThanOrEqual(
            end.maxY, barTop, "At the end of the list, the last row \(end) must stay above the bar (top \(barTop))")
        last.tap()
        XCTAssertTrue(
            app.buttons["backup.bulk.keepDeleted"].firstMatch.waitForHostedExistence(
                timeout: XCUIApplication.dialogWaitTimeout))
        XCTAssertTrue(app.buttons["backup.bulk.backUpAgain"].firstMatch.exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Last page decision"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertLessThan(Date().timeIntervalSince(started), 120, "The native wiring smoke test must stay short")
    }

    private func row(_ number: Int, in app: XCUIApplication) -> XCUIElement {
        app.buttons["backup.failedItem.Deleted \(String(format: "%04d", number)) fixture.heic"].firstMatch
    }

    private func assertLoaded(_ value: String, list: XCUIElement) {
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: list)
        XCTAssertEqual(
            XCTWaiter.wait(for: [loaded], timeout: 30), .completed,
            "Expected \(value); observed \(String(describing: list.value))")
    }

    /// Swipes until a further swipe no longer moves the last row, which is the real end of the list.
    private func scrollToEnd(_ list: XCUIElement, last: XCUIElement) -> CGRect {
        var frame = settledFrame(of: last)
        for _ in 0..<4 {
            list.swipeUp()
            let next = settledFrame(of: last)
            if abs(next.minY - frame.minY) < 0.5 { return next }
            frame = next
        }
        XCTFail("The list did not reach its end; the last row is still at \(frame)")
        return frame
    }

    /// Returns the frame once two reads 0.5 s apart agree.
    private func settledFrame(of element: XCUIElement) -> CGRect {
        var previous = element.frame
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.5)
            let current = element.frame
            if abs(current.minY - previous.minY) < 0.5 { return current }
            previous = current
        }
        XCTFail("The last row did not settle; last read \(previous)")
        return previous
    }

    private func assertHittable(_ row: XCUIElement) {
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in row.isHittable }, object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 20), .completed)
    }
}
