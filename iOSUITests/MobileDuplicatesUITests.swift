import UIKit
import XCTest

final class MobileDuplicatesUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
    }

    override func tearDown() { app.terminate() }

    /// Opens Duplicates with the two fixture groups.
    private func openDuplicates() {
        openDuplicates(fixture: "-EncryptedMemoriesDuplicatesFixture")
        XCTAssertTrue(group(1).waitForHostedExistence())
    }

    private func openDuplicates(fixture: String, dark: Bool = false, extra: [String] = [], language: String = "en") {
        app.launchArguments =
            [
                "-EncryptedMemoriesUITestFixture", fixture, "-AppleLanguages", "(\(language))", "-AppleLocale",
                language == "de" ? "de_AT" : "en_US",
            ] + (dark ? ["-EncryptedMemoriesDarkAppearance"] : []) + extra
        app.launch()
        // Native tabs use buttons; the expanded iPad sidebar uses cells. The role can change with orientation.
        let collectionsTitle = language == "de" ? "Sammlungen" : "Collections"
        let collectionsButton = app.buttons[collectionsTitle].firstMatch
        let collectionsCell = app.cells[collectionsTitle].firstMatch
        let collectionsReady = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in collectionsButton.exists || collectionsCell.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [collectionsReady], timeout: 60), .completed)
        // The entry is a tab button or a sidebar cell. On iOS 26.5 XCTest reports the same element sometimes as
        // hittable and sometimes not, although its frame always lies in the window. The centre tap by coordinate
        // opens the same page everywhere and needs no hit test.
        let collectionsEntry = collectionsButton.exists ? collectionsButton : collectionsCell
        XCTAssertTrue(
            collectionsEntry.waitForHostedExistence(), "the Collections entry exists",
            file: #filePath, line: #line)
        XCTAssertTrue(
            app.windows.firstMatch.frame.contains(collectionsEntry.frame),
            "the Collections entry lies in the window", file: #filePath, line: #line)
        collectionsEntry.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()

        // The list creates rows lazily; Utilities follows the Library rows below the fold on a phone.
        app.openCollectionsRow(app.buttons["duplicates.entry"], in: collectionsTitle)
    }

    private func group(_ index: Int) -> XCUIElement {
        app.scrollViews["duplicates.group.\(index)"].firstMatch
    }

    /// A pull from the summary row at the top of the list that scans the library again on every device. The drag
    /// starts at the row the person sees first, runs for half of the window height and ends slowly with a hold,
    /// so the refresh control also engages on the tall iPad window, where a faster drag from the window centre
    /// reached no refresh.
    private func pullToRefresh() {
        let summary = app.staticTexts["duplicates.count"].firstMatch
        XCTAssertTrue(summary.waitForHostedExistence(), "the summary row lists the copies")
        let start = summary.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let distance = max(400, app.windows.firstMatch.frame.height / 2)
        start.press(
            forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)),
            withVelocity: XCUIGestureVelocity(200), thenHoldForDuration: 0.3)
    }

    private func waitUntilGone(_ element: XCUIElement, _ message: String) {
        XCTAssertEqual(element.waitUntilGone(timeout: 20), .completed, message)
    }

    private func keepScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testRetryReloadsDuplicatesAfterAnInvalidatingMergeFailedToReload() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesFixture", extra: ["-EncryptedMemoriesDuplicatesReloadFailure"])
        XCTAssertTrue(group(1).waitForHostedExistence())
        app.tapOnScreen(app.buttons["duplicates.merge.0"])
        let retry = app.buttons["Try again"].firstMatch
        XCTAssertTrue(retry.waitForHostedExistence())
        XCTAssertTrue(app.staticTexts["The duplicates could not be loaded."].waitForHostedExistence())
        XCTAssertFalse(group(0).exists, "invalidated rows stay hidden")
        waitUntil(app.buttons["duplicates.mergeAll"], "isEnabled == false", "Merge All stays off")
        keepScreenshot("duplicates-ios-reload-failed")

        app.tapOnScreen(retry)
        XCTAssertTrue(group(1).waitForHostedExistence(), "Retry restores the checked list")
        waitUntil(app.buttons["duplicates.mergeAll"], "isEnabled == true", "Retry turns Merge All on again")
        XCTAssertFalse(retry.exists)
        XCTAssertTrue(app.staticTexts["4 identical copies"].waitForHostedExistence())
    }

    func testRetryRestartsTheLibraryCheckAfterTwoServiceInterruptions() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesCheckingFixture",
            extra: ["-EncryptedMemoriesDuplicatesInterruptedCheck"])
        let retry = app.buttons["Try again"].firstMatch
        XCTAssertTrue(retry.waitForHostedExistence(), "two interruptions must end waiting")
        XCTAssertTrue(app.staticTexts["The duplicates could not be loaded."].waitForHostedExistence())
        XCTAssertFalse(app.staticTexts["Duplicates appear here when it is done."].exists)
        keepScreenshot("duplicates-ios-interrupted-check")

        retry.tap()
        XCTAssertTrue(app.staticTexts["No Duplicates"].waitForHostedExistence())
        XCTAssertFalse(retry.exists)
    }

    func testRetryMergesOnlyTheFailedGroupAfterPartialFailure() {
        for language in ["en", "de"] {
            openDuplicates(
                fixture: "-EncryptedMemoriesDuplicatesFixture",
                extra: ["-EncryptedMemoriesDuplicatesMergeFailure"], language: language)
            XCTAssertTrue(group(1).waitForHostedExistence())
            app.buttons["duplicates.mergeAll"].tap()
            let confirmation = app.alerts.firstMatch
            XCTAssertTrue(confirmation.waitForHostedExistence())
            let confirm = confirmation.buttons["duplicates.mergeAll.dialog"].firstMatch
            XCTAssertTrue(confirm.waitForHostedExistence())
            waitUntil(confirm, "isHittable == true", "the alert is ready for a tap")
            confirm.tap()
            let title =
                language == "de"
                ? "Einige Duplikate wurden nicht zusammengeführt" : "Some duplicates were not merged"
            let warning = app.alerts[title]
            XCTAssertTrue(warning.waitForHostedExistence())
            let message =
                language == "de"
                ? "1 von 2 Gruppen konnten nicht zusammengeführt werden."
                : "1 of 2 groups could not be merged."
            XCTAssertTrue(warning.staticTexts[message].exists)
            let retry = warning.buttons["duplicates.retryMerge"].firstMatch
            XCTAssertTrue(retry.exists)
            XCTAssertEqual(retry.label, language == "de" ? "Erneut versuchen" : "Try Again")
            keepScreenshot("duplicates-partial-retry-\(language)")
            retry.tap()
            XCTAssertTrue(
                app.staticTexts[language == "de" ? "Keine Duplikate" : "No Duplicates"]
                    .waitForHostedExistence())
            XCTAssertFalse(warning.exists)
            app.terminate()
        }
    }

    func testPermanentPartialFailureHasAReasonAndOnlyOK() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesFixture",
            extra: ["-EncryptedMemoriesDuplicatesPermanentMergeFailure"])
        XCTAssertTrue(group(1).waitForHostedExistence())
        app.buttons["duplicates.mergeAll"].tap()
        let confirmation = app.alerts.firstMatch
        XCTAssertTrue(confirmation.waitForHostedExistence())
        let confirm = confirmation.buttons["duplicates.mergeAll.dialog"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence())
        waitUntil(confirm, "isHittable == true", "the alert is ready for a tap")
        confirm.tap()
        let warning = app.alerts["Some duplicates were not merged"]
        XCTAssertTrue(warning.waitForHostedExistence())
        XCTAssertFalse(warning.buttons["duplicates.retryMerge"].exists)
        XCTAssertTrue(
            warning.staticTexts.matching(
                NSPredicate(
                    format: "label CONTAINS %@", "These groups could not be merged.")
            ).firstMatch.exists)
        keepScreenshot("duplicates-partial-permanent")
        warning.buttons["OK"].firstMatch.tap()
        XCTAssertTrue(group(0).waitForHostedExistence())
    }

    func testMergeRemovesTheGroupFromDuplicates() {
        openDuplicates()
        let merge = app.buttons["duplicates.merge.0"]
        XCTAssertTrue(merge.waitForHostedExistence())
        app.tapOnScreen(merge)

        waitUntilGone(group(1), "the merged group leaves the list")
        XCTAssertTrue(group(0).waitForHostedExistence(), "the other group stays")
    }

    func testTheInitialCheckHidesCandidatesAndDisablesMergeAll() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesLargeFixture", extra: ["-EncryptedMemoriesDuplicatesSlowCheck"])
        let progress = app.progressIndicators["duplicates.loading"].firstMatch
        XCTAssertTrue(progress.waitForHostedExistence())
        XCTAssertTrue(app.staticTexts["Checking duplicates"].waitForHostedExistence())
        XCTAssertFalse(group(0).exists, "unchecked candidates have no rows or per-group merge")
        XCTAssertFalse(app.staticTexts["No Duplicates"].exists)
        XCTAssertFalse(app.staticTexts["duplicates.count"].exists)
        XCTAssertFalse(app.staticTexts["duplicates.metadataCheck"].exists)
        XCTAssertFalse(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS 'Merge frees' OR label CONTAINS 'Merging all frees'")
            ).firstMatch.exists)

        let mergeAll = app.buttons["duplicates.mergeAll"]
        XCTAssertTrue(mergeAll.waitForHostedExistence(), "the toolbar action stays visible")
        waitUntil(mergeAll, "isEnabled == false", "the final checked list must arrive first")
        XCTAssertFalse(app.buttons["duplicates.mergeAll.dialog"].exists)
    }

    func testTheInitialScanUsesTheSameSlimLoadingLayout() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesLargeFixture", extra: ["-EncryptedMemoriesDuplicatesSlowScan"])
        let progress = app.activityIndicators["duplicates.loading"].firstMatch
        XCTAssertTrue(progress.waitForHostedExistence())
        XCTAssertTrue(app.staticTexts["Checking duplicates"].waitForHostedExistence())
        XCTAssertTrue(
            app.staticTexts["Looking for identical copies in your library."].waitForHostedExistence())
        let mergeAll = app.buttons["duplicates.mergeAll"]
        XCTAssertTrue(mergeAll.waitForHostedExistence(), "the toolbar action stays visible")
        waitUntil(mergeAll, "isEnabled == false", "the final checked list must arrive first")
        XCTAssertFalse(group(0).exists)
        XCTAssertEqual(
            progress.frame.midX, app.staticTexts["Looking for identical copies in your library."].frame.midX,
            accuracy: 1)
        keepScreenshot("duplicates-ios-slim-scan")
    }

    func testMergeAllUsesAnAlertWithShortLocalizedActionsAndCancelKeepsTheGroups() throws {
        for language in ["en", "de"] {
            openDuplicates(fixture: "-EncryptedMemoriesDuplicatesFixture", language: language)
            let tabTitles = language == "de" ? XCUIApplication.germanTabTitles : XCUIApplication.englishTabTitles
            let verticalColumn = try app.verticalTabColumn(titles: tabTitles)
            revealGroup(1)
            app.buttons["duplicates.mergeAll"].tap()
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForHostedExistence(), "Merge All uses a native alert")
            let confirm = alert.buttons["duplicates.mergeAll.dialog"].firstMatch
            let cancel = alert.buttons[language == "de" ? "Abbrechen" : "Cancel"].firstMatch
            XCTAssertTrue(confirm.exists)
            XCTAssertEqual(confirm.label, language == "de" ? "Zusammenführen" : "Merge")
            XCTAssertTrue(confirm.isEnabled)
            waitUntil(confirm, "isHittable == true", "the Merge action is ready for a tap")
            waitUntil(cancel, "isHittable == true", "the Cancel action is ready for a tap")
            // SwiftUI exposes the Merge action and its same-frame child as two accessibility buttons.
            let visibleActions = Set(
                alert.buttons.allElementsBoundByIndex.map { "\($0.label)|\($0.frame)" })
            XCTAssertEqual(visibleActions.count, 2)
            XCTAssertTrue(
                alert.staticTexts[language == "de" ? "4 exakte Kopien zusammenführen?" : "Merge 4 Exact Copies?"].exists
            )
            let message = alert.staticTexts[
                language == "de"
                    ? "Die Kopien sind identisch. Ein Foto jeder Gruppe bleibt, mit Favoriten und Alben. 2 Fotos kommen in „Zuletzt gelöscht“."
                    : "The copies are identical. One photo of each group stays, with its favorites and albums. 2 photos move to Recently Deleted."
            ]
            XCTAssertTrue(message.exists)
            // The system places the native alert. Beside a vertical tab bar its centre depends on the simulator
            // build: on the outer display of iPhone Duo (window 466 wide, tab column at x 394-442), iOS 27.1 build
            // 24A94401 centres it at 221, between the window edge and the outer edge of the tab column, and build
            // 24A94425 at 191, on the list column. Beside a vertical bar the test therefore checks that the alert,
            // with both actions, lies whole in the window and leaves the tab column free; horizontal bars keep the
            // window centre.
            let window = app.windows.firstMatch.frame
            let alertFrame = alert.frame
            XCTAssertFalse(alertFrame.isEmpty)
            XCTAssertTrue(window.contains(alertFrame), "the alert \(alertFrame) fits within the window \(window)")
            XCTAssertTrue(alertFrame.contains(confirm.frame), "the Merge action fits within the alert")
            XCTAssertTrue(alertFrame.contains(cancel.frame), "the Cancel action fits within the alert")
            if let column = verticalColumn {
                XCTAssertFalse(alertFrame.intersects(column), "the alert leaves the tab column \(column) free")
            } else {
                XCTAssertEqual(alertFrame.midX, window.midX, accuracy: 2)
            }
            print(
                "[Duplicates alert] language=\(language) alert=\(alert.frame) confirm=\(confirm.frame) cancel=\(cancel.frame)"
            )
            keepScreenshot("duplicates-ios-merge-alert-\(language)")
            let textRegion = alert.scrollViews.firstMatch
            for _ in 0..<8 where message.frame.maxY > textRegion.frame.maxY + 2 { textRegion.swipeUp() }
            XCTAssertLessThanOrEqual(message.frame.maxY, textRegion.frame.maxY + 2, "the entire message can be read")
            XCTAssertTrue(confirm.isHittable)
            XCTAssertTrue(cancel.isHittable)
            keepScreenshot("duplicates-ios-merge-alert-message-end-\(language)")
            cancel.tap()
            waitUntilGone(alert, "Cancel dismisses the alert")
            revealGroup(0, scrollingUp: false)
            revealGroup(1)
            // A merge that Cancel failed to stop would remove the group.
            XCTAssertEqual(group(1).waitUntilGone(timeout: 4), .timedOut, "Cancel starts no merge")
            app.terminate()
        }
    }

    /// Large accessibility text can put a fixture group below the viewport; reach the real row by scrolling.
    private func revealGroup(_ index: Int, scrollingUp: Bool = true) {
        app.reveal(group(index), swipingUp: scrollingUp)
        XCTAssertTrue(group(index).waitForHostedExistence(), "every fixture group remains in the list")
    }

    func testMergeAllMergesEveryGroupAfterTheConfirmation() throws {
        openDuplicates()
        let mergeAll = app.buttons["duplicates.mergeAll"]
        XCTAssertTrue(mergeAll.waitForHostedExistence())
        mergeAll.tap()

        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForHostedExistence())
        let confirm = alert.buttons["duplicates.mergeAll.dialog"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence())
        confirm.tap()

        waitUntilGone(group(0), "every group leaves the list")
        XCTAssertTrue(app.staticTexts["No Duplicates"].waitForHostedExistence())
    }

    func testStopEndsMergeAllAfterTheRunningBatchAndKeepsTheOtherGroups() throws {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesLargeFixture", extra: ["-EncryptedMemoriesDuplicatesSlowMerge"])
        XCTAssertTrue(group(0).waitForHostedExistence())
        let mergeAll = app.buttons["duplicates.mergeAll"]
        XCTAssertTrue(mergeAll.waitForHostedExistence())
        mergeAll.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForHostedExistence())
        let confirm = alert.buttons["duplicates.mergeAll.dialog"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence())
        confirm.tap()

        XCTAssertTrue(app.staticTexts["Merging Duplicates"].waitForHostedExistence(), "the progress row shows")
        let stop = app.buttons["duplicates.stopMerge"]
        XCTAssertTrue(stop.waitForHostedExistence())
        app.tapOnScreen(stop)

        let notice = app.staticTexts
            .matching(
                NSPredicate(format: "label BEGINSWITH 'Merging stopped.' AND label ENDSWITH 'groups were merged.'")
            )
            .firstMatch
        XCTAssertTrue(notice.waitForHostedExistence(), "the notice counts the merged groups")
        app.alerts.buttons["OK"].firstMatch.tap()
        XCTAssertTrue(group(0).waitForHostedExistence(), "the groups that did not merge stay")
        XCTAssertFalse(app.buttons["duplicates.stopMerge"].exists)
    }

    private func member(_ group: Int, _ index: Int) -> XCUIElement {
        app.buttons["duplicates.member.\(group).\(index)"]
    }

    private func waitUntil(_ element: XCUIElement, _ predicate: String, _ message: String) {
        XCTAssertEqual(element.wait(until: predicate, timeout: 10), .completed, message)
    }

    func testDifferingCopiesOpenInTheLibraryViewerAndLeaveAfterTheTrash() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesFixture", extra: ["-EncryptedMemoriesDuplicatesDifferingDetails"])
        XCTAssertTrue(group(0).waitForHostedExistence(), "the identical copies stay a group")
        XCTAssertFalse(group(1).exists, "copies with other details are no duplicates")
        let row = app.buttons["duplicates.differing"]
        XCTAssertTrue(row.waitForHostedExistence())
        XCTAssertEqual(row.label, "Same Photo, Different Details, 1 group")
        keepScreenshot("duplicates-ios-differing-row")

        app.tapOnScreen(row)

        let message = app.staticTexts["duplicates.differing.count"]
        XCTAssertTrue(message.waitForHostedExistence())
        XCTAssertEqual(app.staticTexts["duplicates.differing.line.0"].label, "Differs in dimensions")
        let copy = app.buttons["duplicates.differing.member.0.1"]
        XCTAssertTrue(copy.waitForHostedExistence())
        keepScreenshot("duplicates-ios-differing-list")
        copy.tap()

        let trash = app.buttons["Move to Trash"].firstMatch
        XCTAssertTrue(trash.waitForHostedExistence(), "the library viewer offers Move to Trash")
        XCTAssertFalse(app.buttons["duplicates.viewer.keep"].exists, "no merge tool for differing copies")
        XCTAssertFalse(app.buttons["duplicates.viewer.merge"].exists, "no merge tool for differing copies")
        keepScreenshot("duplicates-ios-differing-viewer")
        trash.tap()
        let confirm = app.alerts.buttons["Move to Trash"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence(), "the existing confirmation asks first")
        confirm.tap()

        waitUntilGone(message, "the list closes once its last group has one copy left")
        XCTAssertTrue(group(0).waitForHostedExistence(), "the identical copies stay")
        XCTAssertFalse(row.exists, "no differing copies are left")

        // The fixture lists the deleted copy again on the next scan; the list stays closed until the person opens it.
        pullToRefresh()
        XCTAssertTrue(row.waitForHostedExistence(), "the rescan lists the differing copies again")
        XCTAssertEqual(message.wait(until: "exists == true", timeout: 4), .timedOut, "the list does not open by itself")
    }

    /// The review list marks the copy with the most details. Cancel on its confirmation moves nothing; the
    /// confirmation moves the other copies to the Trash, so the list closes like after a trash in the viewer.
    func testTheKeepSuggestionMovesTheOtherCopiesToTheTrashOnlyAfterTheConfirmation() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesFixture", extra: ["-EncryptedMemoriesDuplicatesDifferingDetails"])
        XCTAssertTrue(group(0).waitForHostedExistence(), "the identical copies stay a group")
        let row = app.buttons["duplicates.differing"]
        XCTAssertTrue(row.waitForHostedExistence())
        app.tapOnScreen(row)

        let message = app.staticTexts["duplicates.differing.count"]
        XCTAssertTrue(message.waitForHostedExistence())
        // The fixture's second copy carries the dimensions that the first lacks.
        let suggested = app.buttons["duplicates.differing.member.0.1"]
        XCTAssertTrue(suggested.waitForHostedExistence())
        waitUntil(suggested, "isSelected == true", "the copy with the most details is marked")
        XCTAssertFalse(app.buttons["duplicates.differing.member.0.0"].isSelected)
        keepScreenshot("duplicates-ios-keep-suggested")
        let keep = app.buttons["duplicates.differing.keepSuggested.0"]
        XCTAssertTrue(keep.waitForHostedExistence())
        let all = app.buttons["duplicates.differing.keepSuggestedAll"]
        app.tapOnScreen(app.buttons["duplicates.differing.choose.0.0"])
        waitUntil(all, "isEnabled == false", "Merge All leaves a group in which the person chose another copy")
        XCTAssertFalse(suggested.isSelected)
        keepScreenshot("duplicates-ios-differing-choice")
        app.tapOnScreen(app.buttons["duplicates.differing.choose.0.1"])
        waitUntil(all, "isEnabled == true", "the suggested copy is chosen again")

        app.tapOnScreen(keep)
        let cancel = app.alerts.buttons["duplicates.differing.keepSuggested.cancel"].firstMatch
        XCTAssertTrue(cancel.waitForHostedExistence(), "the confirmation asks first")
        waitUntil(cancel, "isHittable == true", "the cancel action is ready for a tap")
        cancel.tap()
        waitUntilGone(cancel, "Cancel closes the confirmation")
        XCTAssertTrue(message.exists, "Cancel moves nothing, so the list stays")
        XCTAssertTrue(suggested.isSelected, "the mark stays")

        all.tap()
        let confirm = app.alerts.buttons["duplicates.differing.keepSuggestedAll.dialog"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence(), "Merge All in the toolbar asks, too")
        waitUntil(confirm, "isHittable == true", "the confirm action is ready for a tap")
        confirm.tap()

        waitUntilGone(message, "the list closes once its last group has one copy left")
        XCTAssertTrue(group(0).waitForHostedExistence(), "the identical copies stay")
        XCTAssertFalse(row.exists, "no differing copies are left")
    }

    /// A keep that the server refuses tells why once, on the review list only, and the group then says why it has
    /// no suggestion.
    func testARefusedKeepTellsWhyOnceAndTheGroupKeepsItsReason() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesFixture",
            extra: ["-EncryptedMemoriesDuplicatesDifferingDetails", "-EncryptedMemoriesDuplicatesKeepRefused"])
        let row = app.buttons["duplicates.differing"]
        XCTAssertTrue(row.waitForHostedExistence())
        app.tapOnScreen(row)
        let keep = app.buttons["duplicates.differing.keepSuggested.0"]
        XCTAssertTrue(keep.waitForHostedExistence())

        app.tapOnScreen(keep)
        let confirm = app.alerts.buttons["duplicates.differing.keepSuggested.dialog"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence())
        waitUntil(confirm, "isHittable == true", "the confirm action is ready for a tap")
        confirm.tap()

        let ok = app.alerts.buttons["duplicates.differing.keepResult.ok"].firstMatch
        XCTAssertTrue(ok.waitForHostedExistence(), "the review list says why the copies stayed")
        keepScreenshot("duplicates-ios-keep-refused")
        waitUntil(ok, "isHittable == true", "the OK action is ready for a tap")
        ok.tap()
        waitUntilGone(ok, "OK closes the notice")
        XCTAssertTrue(
            app.staticTexts["duplicates.differing.noSuggestion.0"].waitForHostedExistence(),
            "the group says why it has no suggestion")
        XCTAssertFalse(keep.exists, "the refused suggestion does not come back")
        XCTAssertTrue(app.buttons["duplicates.differing.compare.0"].exists, "the person can compare the copies")
        XCTAssertFalse(
            app.buttons["duplicates.differing.keepSuggestedAll"].isEnabled, "Merge All stays and has nothing to do")

        app.backButton(to: "Duplicates").tap()
        XCTAssertEqual(
            app.alerts.firstMatch.wait(until: "exists == true", timeout: 4), .timedOut,
            "the Duplicates screen does not show the notice again")
    }

    func testPossiblyIdenticalPhotosOpenInTheLibraryViewerAndLeaveAfterTheTrash() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesFixture", extra: ["-EncryptedMemoriesDuplicatesPossibleDetails"])
        XCTAssertTrue(group(0).waitForHostedExistence(), "the identical copies stay a group")
        let row = app.buttons["duplicates.possible"]
        XCTAssertTrue(row.waitForHostedExistence(), "the check lists the possibly identical photos")
        XCTAssertEqual(row.label, "Possibly the Same Photo, 1 group")
        keepScreenshot("duplicates-ios-possible-row")

        app.tapOnScreen(row)

        let message = app.staticTexts["duplicates.possible.message"]
        XCTAssertTrue(message.waitForHostedExistence())
        XCTAssertEqual(app.staticTexts["duplicates.possible.line.0"].label, "Differs in file type and file size")
        let copy = app.buttons["duplicates.possible.member.0.1"]
        XCTAssertTrue(copy.waitForHostedExistence())
        XCTAssertEqual(copy.label, "Copy 2 of 2, 1.2 MB", "each copy says its size")
        keepScreenshot("duplicates-ios-possible-list")
        // The action below the group opens its first copy, as a tap on that copy does.
        app.tapOnScreen(app.buttons["duplicates.possible.compare.0"])

        let trash = app.buttons["Move to Trash"].firstMatch
        XCTAssertTrue(trash.waitForHostedExistence(), "the library viewer offers Move to Trash")
        XCTAssertFalse(app.buttons["duplicates.viewer.keep"].exists, "no merge tool for different files")
        XCTAssertFalse(app.buttons["duplicates.viewer.merge"].exists, "no merge tool for different files")
        trash.tap()
        let confirm = app.alerts.buttons["Move to Trash"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence(), "the existing confirmation asks first")
        confirm.tap()

        waitUntilGone(message, "the list closes once its last group has one copy left")
        XCTAssertTrue(group(0).waitForHostedExistence(), "the identical copies stay")
        XCTAssertFalse(row.exists, "no possibly identical photos are left")
    }

    func testGoingBackFromThePossiblyIdenticalPhotosKeepsTheDuplicatesAndTheRow() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesFixture", extra: ["-EncryptedMemoriesDuplicatesPossibleDetails"])
        XCTAssertTrue(group(0).waitForHostedExistence())
        let row = app.buttons["duplicates.possible"]
        XCTAssertTrue(row.waitForHostedExistence())
        app.tapOnScreen(row)
        let message = app.staticTexts["duplicates.possible.message"]
        XCTAssertTrue(message.waitForHostedExistence())

        app.backButton(to: "Duplicates").tap()

        waitUntilGone(message, "Back shows the duplicates")
        XCTAssertTrue(group(0).waitForHostedExistence(), "the identical copies stay")
        XCTAssertTrue(row.waitForHostedExistence(), "the possibly identical photos stay listed")
        XCTAssertFalse(app.activityIndicators["duplicates.loading"].exists, "Back does not check the library again")

        // Going back closes the review list; the row opens it again, so the person can return to the list.
        app.tapOnScreen(row)
        XCTAssertTrue(message.waitForHostedExistence(), "the row opens the review list again")
    }

    func testLeavingDuplicatesFromTheDifferingCopiesClosesThemAndTheNextVisitLoadsAgain() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesFixture",
            extra: ["-EncryptedMemoriesDuplicatesDifferingDetails", "-EncryptedMemoriesDuplicatesRescanDropsGroup"])
        let row = app.buttons["duplicates.differing"]
        XCTAssertTrue(row.waitForHostedExistence())
        app.tapOnScreen(row)
        let message = app.staticTexts["duplicates.differing.count"]
        XCTAssertTrue(message.waitForHostedExistence())

        // A tap on the shown tab goes back to Collections at once, past the Duplicates screen.
        app.buttons["Collections"].firstMatch.tap()

        let entry = app.buttons["duplicates.entry"]
        waitUntilGone(message, "Collections closes the review list")
        app.scrollIntoView(entry, below: app.navigationBars["Collections"])
        XCTAssertTrue(entry.waitForHostedExistence(), "Collections shows again")
        XCTAssertFalse(message.exists)
        app.tapOnScreen(entry)
        XCTAssertTrue(group(0).waitForHostedExistence())
        XCTAssertFalse(message.exists, "the next visit starts on the duplicates")
        // The next visit loads again; this fixture's second scan leaves out the differing copies.
        XCTAssertEqual(row.waitUntilGone(timeout: 20), .completed, "the next visit scans the library again")
    }

    func testGoingBackFromTheDifferingCopiesKeepsTheDuplicatesWithoutAScan() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesFixture",
            extra: ["-EncryptedMemoriesDuplicatesDifferingDetails", "-EncryptedMemoriesDuplicatesRescanDropsGroup"])
        XCTAssertTrue(group(0).waitForHostedExistence())
        let row = app.buttons["duplicates.differing"]
        XCTAssertTrue(row.waitForHostedExistence())
        app.tapOnScreen(row)
        let message = app.staticTexts["duplicates.differing.count"]
        XCTAssertTrue(message.waitForHostedExistence())

        app.backButton(to: "Duplicates").tap()

        waitUntilGone(message, "Back shows the duplicates")
        XCTAssertTrue(group(0).waitForHostedExistence(), "the identical copies stay")
        XCTAssertFalse(app.activityIndicators["duplicates.loading"].exists, "Back does not check the library again")
        // A scan would drop the last group of this fixture, the differing copies, and with them the row.
        XCTAssertEqual(row.waitUntilGone(timeout: 4), .timedOut, "Back did not scan again")
    }

    func testTappingAPhotoOpensItWithItsGroupAndKeepsItThere() {
        openDuplicates()
        let ranked = member(0, 0)
        let other = member(0, 1)
        XCTAssertTrue(other.waitForHostedExistence())
        XCTAssertTrue(ranked.waitForHostedExistence())
        waitUntil(ranked, "isSelected == true", "the ranked photo is kept first")
        XCTAssertFalse(other.isSelected)
        XCTAssertTrue(other.label.hasPrefix("Copy 2 of 2"), "each copy says its position, got \(other.label)")

        other.tap()

        let keep = app.buttons["duplicates.viewer.keep"]
        XCTAssertTrue(keep.waitForHostedExistence(), "a tap opens the photo with the merge tools")
        waitUntil(keep, "label == 'Keep This Copy'", "the Keep button names its action")
        XCTAssertEqual(keep.label, "Keep This Copy")
        for action in ["Favorite", "Info"] {
            XCTAssertTrue(
                app.buttons[action].firstMatch.waitForHostedExistence(),
                "the viewer keeps the library action \(action)")
        }
        keep.tap()
        waitUntil(keep, "label == 'Kept'", "the shown photo is kept")

        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(other.waitForHostedExistence())
        waitUntil(other, "isSelected == true", "the list keeps the photo chosen in the viewer")
        XCTAssertFalse(ranked.isSelected)
        waitUntil(other, "label CONTAINS ', kept'", "the kept copy says so")
        XCTAssertTrue(other.label.contains(", kept"), "the kept copy says so, got \(other.label)")
    }

    func testMergeInTheViewerMergesTheGroupAndClosesTheViewer() {
        openDuplicates()
        let other = member(0, 1)
        XCTAssertTrue(other.waitForHostedExistence())
        other.tap()
        let merge = app.buttons["duplicates.viewer.merge"]
        XCTAssertTrue(merge.waitForHostedExistence())

        merge.tap()

        waitUntilGone(merge, "the viewer closes")
        waitUntilGone(group(1), "the merged group leaves the list")
        XCTAssertTrue(group(0).waitForHostedExistence(), "the other group stays")
    }

    func testPullToRefreshScansTheLibraryAgain() {
        openDuplicates(
            fixture: "-EncryptedMemoriesDuplicatesFixture", extra: ["-EncryptedMemoriesDuplicatesRescanDropsGroup"])
        XCTAssertTrue(group(1).waitForHostedExistence())

        pullToRefresh()

        waitUntilGone(group(1), "a refresh scans again and the fixture drops the last group")
    }

    /// The circle of a copy chooses it. The button that appears below the group asks before the merge.
    func testTheCircleChoosesAnotherCopyAndItsButtonAsksBeforeTheMerge() {
        openDuplicates()
        let other = member(0, 1)
        XCTAssertTrue(other.waitForHostedExistence())
        let keep = app.buttons["duplicates.keepChosen.0"]
        XCTAssertFalse(keep.exists, "the preselected copy asks for no choice")

        app.tapOnScreen(app.buttons["duplicates.choose.0.1"])
        waitUntil(other, "isSelected == true", "the circle chooses its copy and does not open it")
        XCTAssertFalse(member(0, 0).isSelected)
        XCTAssertTrue(keep.waitForHostedExistence())
        keepScreenshot("duplicates-ios-choice")
        app.tapOnScreen(keep)
        let cancel = app.alerts.buttons["duplicates.keepSuggested.cancel"].firstMatch
        XCTAssertTrue(cancel.waitForHostedExistence(), "the button asks first")
        waitUntil(cancel, "isHittable == true", "the cancel action is ready for a tap")
        cancel.tap()
        waitUntilGone(cancel, "Cancel closes the confirmation")
        XCTAssertTrue(group(1).exists, "Cancel moves nothing")

        app.tapOnScreen(keep)
        let confirm = app.alerts.buttons["duplicates.keepSuggested.dialog"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence())
        waitUntil(confirm, "isHittable == true", "the confirm action is ready for a tap")
        confirm.tap()

        waitUntilGone(group(1), "the merged group leaves the list")
        XCTAssertTrue(group(0).waitForHostedExistence(), "the other group stays")
    }
}
