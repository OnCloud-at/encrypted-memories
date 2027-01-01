import UIKit
import XCTest

/// Taps through the iOS app like a person does, on the offline fixture account: no Proton account, no network.
/// The app runs in English so the tests can find controls by their visible names.
final class MobileLibraryUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ arguments: String...) {
        app = UITestApplication.launchEnglishFixture(arguments)
    }

    override func tearDown() { app?.terminate() }

    /// Device Hub sets the native pose manually; this test verifies the long library and real dense scrolling.
    func testLargeGridFixtureRetainsSelectionWhileDenseRowScrolls() throws {
        launch("-EncryptedMemoriesLargeGridFixture", "-EncryptedMemoriesDenseGridSmoke")
        // The grid still moves to its newest edge when its first cells appear, so wait for the last position.
        let newest = app.descendants(matching: .any).matching(NSPredicate(format: "value == '3,601 of 3,601'"))
        XCTAssertTrue(
            newest.firstMatch.waitForHostedExistence(),
            "Six sections contain 3,600 photos and the existing video, and the grid opens at the newest")
        app.buttons["Select"].tap()
        let window = app.windows.firstMatch
        let windowSnapshot = try window.snapshot()
        let photos = windowSnapshot.matchingSubtree { $0.elementType == .button && $0.label.hasPrefix("Photo, ") }
        XCTAssertGreaterThan(photos.count, 0)
        // Metal photo elements have frames but do not report hittability. Use the visible projection's upper third.
        let witnessIndex = photos.count / 3
        let witness = photos[witnessIndex]
        XCTAssertTrue(windowSnapshot.frame.contains(witness.frame), "The witness must be a complete visible tile")
        let witnessY = witness.frame.midY
        // The touch profile changes above 820 points of usable grid width, excluding any sidebar.
        let gridWidth = photos.reduce(CGRect.null) { $0.union($1.frame) }.width
        let columns = gridWidth > 820 ? 30 : 20
        let row = photos.filter { abs($0.frame.midY - witnessY) < 0.5 }
        XCTAssertEqual(row.count, columns, "The grid must reach its densest level at width \(gridWidth)")
        let label = witness.label
        let position = witness.value as? String
        let witnessElement = app.buttons.matching(
            NSPredicate(format: "label == %@ AND value == %@", label, position ?? "")
        ).firstMatch
        witnessElement.tap()
        XCTAssertTrue(wait(for: witnessElement, "isSelected == true"))
        let oldY = witness.frame.midY
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
        start.press(forDuration: 0.05, thenDragTo: end)
        let selected = app.buttons.matching(NSPredicate(format: "label == %@ AND value == %@", label, position ?? ""))
            .firstMatch
        XCTAssertTrue(wait(for: selected, "isSelected == true"))
        XCTAssertGreaterThan(selected.frame.midY, oldY + 20, "The dense row must actually scroll")
    }

    func testUpdateShowsTheNewFeaturesOnce() {
        app = UITestApplication.make()
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesIntroductionUpdate",
            "-EncryptedMemoriesSmartCollectionsFixture",
            "-EncryptedMemoriesIntroductionReset", "-EncryptedMemoriesRunningBackupFixture",
            "-AppleLanguages", "(de)", "-AppleLocale", "de_AT",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launch()
        let next = app.buttons["introduction.next"]
        let close = app.buttons["introduction.done"]
        XCTAssertTrue(next.waitForHostedExistence(), "The update appears while the backup is running")
        let title = app.staticTexts["introduction.title.0"]
        XCTAssertTrue(title.waitForHostedExistence())
        XCTAssertEqual(title.label, "Sammlungen, neu geordnet")
        XCTAssertTrue(app.staticTexts["Neu in dieser Version"].exists)
        title.swipeLeft()
        let people = app.scrollViews["introduction.picture.1"]
        XCTAssertTrue(people.waitForHostedExistence())
        XCTAssertTrue(people.staticTexts["Benötigt die intelligente Suche."].waitForHostedExistence())
        let faces = people.switches["smartsearch.faces"]
        XCTAssertTrue(faces.waitForHostedExistence())
        XCTAssertEqual(faces.value as? String, "0")
        if !faces.isHittable { people.swipeUp() }
        faces.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(wait(for: faces, "value == '1'"))
        XCTAssertTrue(people.staticTexts["Benötigt die intelligente Suche."].exists)
        next.tap()
        let picture = app.scrollViews["introduction.picture.2"]
        XCTAssertTrue(picture.waitForHostedExistence())
        let copy = picture.staticTexts["Identische Fotos auf einmal zusammenführen, ähnliche selbst vergleichen."]
        XCTAssertTrue(copy.waitForHostedExistence())
        if !picture.frame.contains(copy.frame) { picture.swipeUp() }
        XCTAssertGreaterThan(copy.frame.height, 100, "The journey uses the largest text size")
        XCTAssertTrue(picture.frame.insetBy(dx: -1, dy: -1).contains(copy.frame), "The sentence fits after scrolling")
        XCTAssertTrue(next.isHittable)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Duplicates at the largest text size"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        next.tap()
        XCTAssertTrue(close.waitForHostedExistence())
        let backup = app.switches["introduction.backup"]
        XCTAssertTrue(backup.waitForHostedExistence())
        XCTAssertEqual(backup.value as? String, "1", "An existing backup remains enabled")
        let backupScreenshot = XCTAttachment(screenshot: app.screenshot())
        backupScreenshot.name = "Photos backup tour"
        backupScreenshot.lifetime = .keepAlways
        add(backupScreenshot)
        close.tap()
        XCTAssertTrue(close.waitForHostedDisappearance())
        app.terminate()

        launch("-EncryptedMemoriesIntroductionUpdate")
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        XCTAssertFalse(next.waitForExistence(timeout: 5))
    }

    func testLibraryShowsThePhotosOfTheAccount() {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence(), "the library grid shows no photo")
        XCTAssertTrue(app.buttons["Select"].exists)
    }

    func testFirstSignInOffersPhotosBackupOff() {
        app = UITestApplication.make()
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesIntroductionFirstSignIn",
            "-EncryptedMemoriesSmartCollectionsFixture",
            "-EncryptedMemoriesIntroductionReset", "-AppleLanguages", "(de)", "-AppleLocale", "de_AT",
        ]
        app.resetAuthorizationStatus(for: .photos)
        app.launch()

        let next = app.buttons["introduction.next"]
        XCTAssertTrue(next.waitForHostedExistence())
        let title = app.staticTexts["introduction.title.0"]
        XCTAssertTrue(title.waitForHostedExistence())
        XCTAssertEqual(title.label, "Sammlungen")
        XCTAssertFalse(app.staticTexts["Neu in dieser Version"].exists)
        next.tap()
        let people = app.staticTexts["introduction.title.1"]
        XCTAssertTrue(people.waitForHostedExistence())
        XCTAssertEqual(people.label, "Personen und intelligente Sammlungen")
        let detail = app.scrollViews["introduction.picture.1"]
        XCTAssertTrue(detail.staticTexts["Gruppiere Fotos nach Personen."].waitForHostedExistence())
        XCTAssertFalse(detail.staticTexts["Benötigt die intelligente Suche."].exists)
        let recognition = detail.switches["smartsearch.faces"]
        XCTAssertTrue(recognition.waitForHostedExistence())
        XCTAssertEqual(recognition.value as? String, "0")
        if !recognition.isHittable { detail.swipeUp() }
        recognition.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(wait(for: recognition, "value == '1'"))
        next.tap()
        XCTAssertTrue(app.staticTexts["introduction.title.2"].waitForHostedExistence())
        next.tap()

        let backup = app.switches["introduction.backup"]
        XCTAssertTrue(backup.waitForHostedExistence())
        XCTAssertEqual(backup.value as? String, "0")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "First sign-in Photos backup off"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        backup.tap()
        let explanation = app.staticTexts["introduction.backup.access"]
        XCTAssertTrue(explanation.waitForHostedExistence())
        XCTAssertTrue(app.buttons["introduction.backup.continue"].exists)
        XCTAssertFalse(app.buttons["introduction.done"].exists)
        let accessScreenshot = XCTAttachment(screenshot: app.screenshot())
        accessScreenshot.name = "Photos backup access explanation"
        accessScreenshot.lifetime = .keepAlways
        add(accessScreenshot)
    }

    /// A slow inspection drag shows no date label. A brisk drag shows the month and year beside the scroll indicator,
    /// and the label fades out after the scrolling stops. The DEBUG test element keeps the last state and counts the
    /// appearances (and the appearances laid out opaque inside the grid), because XCTest queries wait for an idle app
    /// and can run after the short-lived label faded.
    func testBriskSwipeShowsTheMonthBesideTheScrollIndicator() throws {
        launch("-EncryptedMemoriesScrollDateLabelProbe")
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        let label = app.descendants(matching: .any)["timeline.scrollDateLabel"]
        XCTAssertTrue(label.waitForHostedExistence())
        XCTAssertEqual(label.value as? String, "hidden 0 0", "the date label is not permanent")
        let window = app.windows.firstMatch
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(
            forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 200)),
            withVelocity: XCUIGestureVelocity(200), thenHoldForDuration: 0.3)
        XCTAssertEqual(label.value as? String, "hidden 0 0", "a slow inspection drag shows no date label")
        start.press(
            forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 360)),
            withVelocity: XCUIGestureVelocity(1_500), thenHoldForDuration: 0.1)
        XCTAssertTrue(
            wait(for: label, "value == 'visible 1 1' OR value == 'hidden 1 1'", timeout: 10),
            "a brisk drag shows the date label once, opaque and inside the grid, got \(label.value ?? "nil")")
        XCTAssertTrue(label.label.hasSuffix(" 2026"), "month and year of the fixture photos, got \(label.label)")
        XCTAssertGreaterThan(label.frame.midX, window.frame.midX, "the label sits on the scroll indicator side")
        XCTAssertTrue(
            wait(for: label, "value == 'hidden 1 1'", timeout: 10),
            "the label fades out after the scrolling stops")
    }

    /// In landscape the brisk swipe still shows the month and year beside the scroll indicator (#1605), in both
    /// landscape orientations: the camera occlusion can sit on the trailing side in one of them. The teardown
    /// block restores portrait, also after a failed assertion, so later tests never start turned.
    func testBriskSwipeShowsTheMonthBesideTheScrollIndicatorInLandscape() throws {
        launch("-EncryptedMemoriesScrollDateLabelProbe")
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        let label = app.descendants(matching: .any)["timeline.scrollDateLabel"]
        XCTAssertTrue(label.waitForHostedExistence())
        XCTAssertEqual(label.value as? String, "hidden 0 0", "the date label is not permanent")
        let scene = app.descendants(matching: .any)["timeline.sceneOrientation"]
        XCTAssertTrue(scene.waitForHostedExistence())
        var shows = 0
        for orientation in [UIDeviceOrientation.landscapeLeft, UIDeviceOrientation.landscapeRight] {
            if shows > 0 {
                XCTAssertTrue(app.turnWindow(to: .portrait, confirming: scene), "the window must return to portrait")
            }
            guard app.turnWindow(to: orientation, confirming: scene) else {
                let value = scene.value as? String
                if shows == 0, value?.hasSuffix(" locked") == true {
                    throw XCTSkip("The window scene reports that its orientation is locked")
                }
                XCTFail("The window scene did not reach \(orientation), got \(value ?? "nil")")
                return
            }
            let window = app.windows.firstMatch
            XCTAssertGreaterThan(window.frame.width, window.frame.height, "the window must be landscape")
            shows += 1
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            start.press(
                forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 200)),
                withVelocity: XCUIGestureVelocity(1_500), thenHoldForDuration: 0.1)
            XCTAssertTrue(
                wait(
                    for: label,
                    "value == 'visible \(shows) \(shows)' OR value == 'hidden \(shows) \(shows)'", timeout: 10),
                "a brisk drag in \(orientation) shows the date label opaque and inside the grid, "
                    + "got \(label.value ?? "nil")")
            XCTAssertTrue(label.label.hasSuffix(" 2026"), "month and year of the fixture photos, got \(label.label)")
            XCTAssertGreaterThan(label.frame.midX, window.frame.midX, "the label sits on the scroll indicator side")
            XCTAssertTrue(
                window.frame.contains(label.frame),
                "the label stays inside the window in \(orientation), got \(label.frame) in \(window.frame)")
            XCTAssertTrue(
                wait(for: label, "value == 'hidden \(shows) \(shows)'", timeout: 10),
                "the label fades out after the scrolling stops")
        }
        XCTAssertEqual(shows, 2, "the window must turn to both landscape orientations")
    }

    /// A slow scroll reveals the native thumb. Resolve it once after the movement, before it fades.
    /// A coordinate relative to the thumb makes XCTest look up the moving element again for each drag point.
    /// On a slow device that can turn the press into a long press on the photo behind the thumb.
    private func revealScrollThumb(in window: XCUIElement, expectedLabel: String? = nil) throws -> XCUICoordinate {
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(
            forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 60)),
            withVelocity: XCUIGestureVelocity(200), thenHoldForDuration: 0.1)
        let snapshot = try window.snapshot()
        if let expectedLabel {
            let label = try XCTUnwrap(snapshot.matchingSubtree { $0.identifier == "timeline.scrollDateLabel" }.first)
            XCTAssertEqual(label.value as? String, expectedLabel, "a slow scroll shows no date label")
        }
        let thumb = try XCTUnwrap(snapshot.matchingSubtree { $0.identifier == "timeline.scrollIndicatorThumb" }.first)
        let frame = thumb.frame
        XCTAssertFalse(frame.isEmpty, "the probe exposes the native thumb frame")
        XCTAssertTrue(snapshot.frame.contains(frame), "the native thumb must be inside the window")
        return window.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: frame.midX - snapshot.frame.minX, dy: frame.midY - snapshot.frame.minY))
    }

    /// The native indicator owns the gesture; the label only observes it. The probe retains its last placed frame.
    func testNativeIndicatorGestureShowsTheLabelAndLeavesItAtTheUsualEdge() throws {
        launch("-EncryptedMemoriesScrollDateLabelProbe")
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        let label = app.descendants(matching: .any)["timeline.scrollDateLabel"]
        XCTAssertTrue(label.waitForHostedExistence())
        let window = app.windows.firstMatch
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(
            forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 300)),
            withVelocity: XCUIGestureVelocity(1_500), thenHoldForDuration: 0.1)
        XCTAssertTrue(wait(for: label, "value == 'hidden 1 1'", timeout: 10))
        let normalRight = label.frame.maxX
        let target = try revealScrollThumb(in: window, expectedLabel: "hidden 1 1")
        target.press(
            forDuration: 0.6, thenDragTo: target.withOffset(CGVector(dx: 0, dy: -100)),
            withVelocity: XCUIGestureVelocity(100), thenHoldForDuration: 0.2)
        XCTAssertTrue(
            wait(for: label, "value == 'visible 2 2' OR value == 'hidden 2 2'", timeout: 10),
            "the indicator gesture shows the label")
        let thumb = app.descendants(matching: .any)["timeline.scrollIndicatorThumb"]
        XCTAssertEqual(thumb.label, "contact 2", "the second label must appear while the native thumb is held")
        XCTAssertEqual(
            label.frame.maxX, normalRight, accuracy: 1,
            "after release the label is at the usual edge; this does not prove an outward slide")
        XCTAssertTrue(app.buttons["Select"].exists, "the native gesture keeps the library open")
        XCTAssertTrue(wait(for: label, "value == 'hidden 2 2'", timeout: 10))
        start.press(
            forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 200)),
            withVelocity: XCUIGestureVelocity(1_500), thenHoldForDuration: 0.1)
        XCTAssertTrue(wait(for: label, "value == 'visible 3 3' OR value == 'hidden 3 3'", timeout: 10))
        XCTAssertEqual(
            label.frame.maxX, normalRight, accuracy: 1, "normal scrolling leaves the label at the usual edge")
    }

    /// In a long library the native indicator maps its short track to thousands of points. Dragging the thumb to the
    /// end, also past the end of its track, keeps the last row at the bottom of the visible grid while the finger
    /// holds the thumb and after it lifts, never near the top above an empty area.
    func testDraggingTheScrollIndicatorToTheEndLeavesTheLastRowAtTheBottom() throws {
        launch("-EncryptedMemoriesScrollDateLabelProbe", "-EncryptedMemoriesLargeGridFixture")
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        let window = app.windows.firstMatch
        let thumb = app.descendants(matching: .any)["timeline.scrollIndicatorThumb"]
        XCTAssertTrue(thumb.waitForHostedExistence())
        let thumbX = thumb.frame.midX
        let windowFrame = window.frame
        XCTAssertGreaterThan(thumbX, windowFrame.midX, "the probe exposes the native thumb frame")
        // The last grid element reports "<n> of <n>", with grouping separators; it can be a photo or a video.
        let lastElement = app.descendants(matching: .any).matching(
            NSPredicate(format: "label MATCHES '(Photo|Video), .*' AND value MATCHES '([0-9,.]+) of \\\\1'")
        ).firstMatch
        let middle = window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: thumbX - windowFrame.minX, dy: windowFrame.height / 2))
        let horizontalBars = app.tabBars.allElementsBoundByIndex.filter(\.exists).map(\.frame)
            .filter { barCoversContent($0, in: windowFrame) && $0.width > $0.height }
        let visibleBottom = horizontalBars.map(\.minY).min().map { min($0, windowFrame.maxY) } ?? windowFrame.maxY
        // The finger ends past the end of the track, which ends above the bottom safe area, but outside the system
        // gesture region at the bottom edge. Without a horizontal tab bar, as on the outer display of iPhone Duo, the
        // track ends close to the window edge, and a touch at the very edge can stop before it reaches the track end.
        let pastTheTrackEnd = window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: thumbX - windowFrame.minX, dy: visibleBottom - windowFrame.minY - 24))
        func pressTheThumb(dragTo target: XCUICoordinate, hold: TimeInterval) throws {
            try revealScrollThumb(in: window).press(
                forDuration: 0.6, thenDragTo: target, withVelocity: XCUIGestureVelocity(400), thenHoldForDuration: hold)
        }
        // A synthesized press can reach the thumb after the indicator faded, and then it scrolls the photos instead.
        // The first scrub must leave the end. Each later press grabs the thumb where the previous one left it, so a
        // press that stopped short of the end continues from there instead of starting again in the middle.
        var held = ""
        var leftTheEnd = false
        for _ in 0..<3 {
            if !leftTheEnd {
                try pressTheThumb(dragTo: middle, hold: 0.2)
                leftTheEnd = !lastElement.exists
                guard leftTheEnd else { continue }
            }
            try pressTheThumb(dragTo: pastTheTrackEnd, hold: 0.3)
            held = thumb.value as? String ?? ""
            if held.hasPrefix("overscroll "), lastElement.exists { break }
        }
        // The probe reports the largest distance past either end while the finger held the thumb. UIKit maps the
        // short track onto the whole library, so its elastic overscroll of a finger past the track end lifted the last
        // row toward the top.
        XCTAssertTrue(held.hasPrefix("overscroll "), "SETUP: the probe saw the held thumb, got '\(held)'")
        XCTAssertTrue(lastElement.exists, "SETUP: the indicator drag must reach the last grid element")
        XCTAssertLessThanOrEqual(
            Int(held.dropFirst("overscroll ".count)) ?? .max, 1,
            "a held thumb stops at the end of the library, got '\(held)'")

        // This wait checks the final rest position after the release; the probe assertion above checks the hold.
        // The elastic bounce returns within a second; a wrong resting offset never does. The bottom inset is the
        // safe area of the bar, which can differ from the reported bar frame by a few points, never by a row.
        let settled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                let frame = lastElement.frame
                return !frame.isEmpty && abs(visibleBottom - frame.maxY) < frame.height
            }, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [settled], timeout: 5), .completed,
            "the last row rests at the bottom of the visible grid (\(visibleBottom)), got \(lastElement.frame)")
    }

    private func zoomOut() throws {
        let width = try app.visiblePhoto(beside: app.verticalTabColumn()).frame.width
        var options = app.buttons["library.options"].firstMatch
        let more = app.navigationBars.buttons["More"].firstMatch
        let optionsNeedOverflow = !options.exists || options.frame.isEmpty
        if optionsNeedOverflow, more.exists {
            more.tap()
            // The native overflow menu exposes the toolbar item's title without its identifier.
            let title = NSPredicate(format: "label BEGINSWITH 'Library Options'")
            options = app.collectionViews.buttons.matching(title).firstMatch
        }
        XCTAssertTrue(options.waitForHostedExistence(), "The library options must be reachable")
        options.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let zoomOut = app.buttons["Zoom Out"].firstMatch
        XCTAssertTrue(zoomOut.waitForHostedExistence(), "Zoom Out must be in the same options menu")
        XCTAssertTrue(zoomOut.isEnabled)
        zoomOut.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(zoomOut.waitForHostedDisappearance(), "The zoom action must close the menu")
        let smaller = try app.visiblePhoto(beside: app.verticalTabColumn(), narrowerThan: width)
        XCTAssertLessThan(smaller.frame.width, width)
    }

    func testLibraryFilterOpensDirectlyAndCanBeCleared() {
        launch()
        XCTAssertTrue(firstVideo.waitForHostedExistence(), "The whole library shows the fixture video")
        let options = app.buttons["library.options"]
        XCTAssertTrue(
            options.waitForHostedExistence(), "The filter must be directly reachable from the bar")
        options.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let photos = app.buttons["Photos"].firstMatch
        XCTAssertTrue(photos.waitForHostedExistence(), "Photos must be in the first menu")
        photos.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(photos.waitForHostedDisappearance())
        XCTAssertTrue(firstVideo.waitForHostedDisappearance(), "The photo filter must hide the video")

        options.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let clear = app.buttons["Remove Filters"].firstMatch
        XCTAssertTrue(clear.waitForHostedExistence())
        clear.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(clear.waitForHostedDisappearance())
        XCTAssertTrue(firstVideo.waitForHostedExistence(), "Clearing must bring the video back")
    }

    func testAPhotoOpensInTheViewerAndClosesAgain() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        try zoomOut()
        try app.visiblePhoto(beside: app.verticalTabColumn()).tap()

        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForHostedExistence(), "the viewer did not open")
        close.tap()

        XCTAssertTrue(firstPhoto.waitForHostedExistence(), "the library did not return")
    }

    /// A similar photo from the Info opens among the similar photos, and Back returns to the photo that the person left.
    func testASimilarPhotoOpensFromTheInfoAndBackReturns() throws {
        launch("-EncryptedMemoriesSimilarPhotosFixture")
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        try app.visiblePhoto(beside: app.verticalTabColumn()).tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForHostedExistence(), "the viewer did not open")
        func openPage(_ position: String) -> XCUIElement {
            app.cells.matching(NSPredicate(format: "value == %@ AND selected == true", position)).firstMatch
        }
        let opened = app.cells.matching(NSPredicate(format: "selected == true")).firstMatch
        XCTAssertTrue(opened.waitForHostedExistence(), "the filmstrip marks no photo")
        let first = try XCTUnwrap(opened.value as? String)

        func match(_ index: Int, of count: Int) -> XCUIElement {
            app.buttons["Info"].firstMatch.tap()
            let details = app.scrollViews["viewer.info"]
            XCTAssertTrue(details.waitForHostedExistence())
            details.swipeUp()
            let photo = app.buttons.matching(identifier: "info.similarPhoto").element(boundBy: index)
            XCTAssertTrue(photo.waitForHostedExistence(), "the Info shows no similar photos")
            XCTAssertEqual(photo.value as? String, "\(index + 1) of \(count)")
            return photo
        }
        let similar = match(1, of: 6)
        attachScreen(named: "Similar Photos in Info")
        let showAll = app.buttons["info.similarPhotos.showAll"]
        XCTAssertTrue(showAll.waitForHostedExistence(), "the longer row offers no way to see all")
        showAll.tap()
        XCTAssertTrue(showAll.waitForHostedDisappearance())
        app.scrollViews["viewer.info"].swipeUp()
        let last = app.buttons.matching(identifier: "info.similarPhoto").element(boundBy: 5)
        XCTAssertTrue(last.waitForHostedExistence())
        XCTAssertTrue(app.frame.contains(last.frame), "the grid does not show the last match")
        attachScreen(named: "All similar photos in Info")
        similar.tap()

        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForHostedExistence(), "the similar photo offers no way back")
        XCTAssertTrue(openPage("2 of 6").waitForHostedExistence(), "another photo than the chosen one opened")
        app.swipeLeft()
        XCTAssertTrue(openPage("3 of 6").waitForHostedExistence(), "swiping did not show the next similar photo")
        // The zoom view in the pager contains the loaded still. The filmstrip has its own thumbnails.
        let still = app.scrollViews.scrollViews.images.firstMatch
        XCTAssertTrue(still.waitForHostedExistence(), "the next photo did not load")
        XCTAssertTrue(still.frame.contains(CGPoint(x: app.frame.midX, y: app.frame.midY)))
        attachScreen(named: "Next similar photo")

        match(0, of: 2).tap()
        XCTAssertTrue(openPage("1 of 2").waitForHostedExistence(), "a second match opens in the same viewer")
        back.tap()
        XCTAssertTrue(openPage(first).waitForHostedExistence(), "Back did not return to the photo \(first)")

        match(1, of: 6).tap()
        XCTAssertTrue(openPage("2 of 6").waitForHostedExistence())
        app.buttons["viewer.mutation"].firstMatch.tap()
        let confirm = app.alerts.buttons["trash.confirmDelete"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence(timeout: XCUIApplication.dialogWaitTimeout))
        confirm.tap()
        XCTAssertTrue(back.waitForHostedDisappearance())
        XCTAssertTrue(close.waitForHostedExistence())
        // The chosen match is one of the newest photos, after the starting photo in the library.
        let position = first.components(separatedBy: " of ")
        let total = try XCTUnwrap(position.last.flatMap(Int.init))
        XCTAssertEqual(opened.value as? String, "\(position[0]) of \(total - 1)")
        close.tap()
        XCTAssertTrue(firstPhoto.waitForHostedExistence(), "the library did not return")
    }

    func testViewerKeepsTheVerticalBarBackgroundBlack() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        guard let column = try app.verticalTabColumn() else {
            throw XCTSkip("The window has no vertical tab column")
        }
        try app.visiblePhoto(beside: column).tap()
        XCTAssertTrue(app.buttons["Close"].waitForHostedExistence())
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        func pixel(x: CGFloat, y: CGFloat) throws -> [UInt8] {
            let rect = CGRect(x: CGFloat(image.width) * x, y: CGFloat(image.height) * y, width: 1, height: 1)
            let point = try XCTUnwrap(image.cropping(to: rect))
            var rgba: [UInt8] = [0, 0, 0, 0]
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            try rgba.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(
                    CGContext(
                        data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(point, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            return rgba
        }
        let photo = try pixel(x: 0.25, y: 0.45)
        XCTAssertGreaterThan(photo[0], 50, "SETUP: the purple fixture photo must be visible")
        let barBackground = try pixel(x: 0.98, y: 0.45)
        XCTAssertLessThan(barBackground[0], 25, "The background beyond the photo must be black")
        XCTAssertLessThan(barBackground[1], 25)
        XCTAssertLessThan(barBackground[2], 25)
    }

    #if ISSUE924_EXPECT_VERTICAL
        func testExpectedVerticalTabColumnIsPresent() throws {
            launch()
            XCTAssertTrue(firstPhoto.waitForHostedExistence())
            XCTAssertNotNil(try app.verticalTabColumn(), "The expected vertical tab column must be present")
        }
    #endif

    /// Swiping sideways pages and swiping down closes the viewer for a video too, also while its stream cannot play.
    func testSwipingDownOnAVideoClosesTheViewer() {
        launch()
        XCTAssertTrue(firstVideo.waitForHostedExistence(), "the library grid shows no video")
        firstVideo.tap()
        XCTAssertTrue(app.buttons["Close"].waitForHostedExistence(), "the viewer did not open")

        let openVideo = app.cells.matching(NSPredicate(format: "label == 'Video' AND selected == true")).firstMatch
        XCTAssertTrue(openVideo.waitForHostedExistence(), "the filmstrip does not mark the video")
        app.swipeRight()
        XCTAssertTrue(openVideo.waitForHostedDisappearance(), "swiping sideways did not leave the video")
        app.swipeLeft()
        XCTAssertTrue(openVideo.waitForHostedExistence(), "swiping back did not return to the video")

        let middle = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 400)))

        XCTAssertTrue(
            wait(for: app.buttons["Close"], "exists == false", timeout: 20), "swiping down did not close the viewer")
        XCTAssertTrue(firstVideo.waitForHostedExistence(), "the library did not return")
    }

    /// The viewer asks again silently after a rate limit and shows no message for it. A failure that a new attempt can
    /// change offers Try again, and one that no attempt changes offers none. The scenario argument makes the fixture
    /// rate-limit the first preparation, fail the second in a changeable way and every later one for good.
    func testTheFailedVideoOffersTryAgainOnlyWhenAnotherAttemptCanChangeIt() {
        launch("-EncryptedMemoriesVideoFailureScenario")
        XCTAssertTrue(firstVideo.waitForHostedExistence(), "the library grid shows no video")
        firstVideo.tap()

        let tryAgain = app.buttons["Try again"]
        XCTAssertTrue(
            tryAgain.waitForHostedExistence(), "a failure that a new attempt can change offers no Try again")
        XCTAssertTrue(app.staticTexts["viewer.playback.unknown"].exists, "the silent retry did not run")
        XCTAssertFalse(app.staticTexts["viewer.playback.quotaOrRateLimited"].exists, "the rate limit showed a message")

        keepScreenshot("Playback failure with retry")
        tryAgain.tap()
        XCTAssertTrue(
            app.staticTexts["viewer.playback.decryptionFailed"].waitForHostedExistence(),
            "Try again did not prepare the video again")
        XCTAssertFalse(app.buttons["Try again"].exists, "a failure that no new attempt changes still offers Try again")
    }

    func testACancelledVideoRequestShowsAFailureWhileTheViewerStaysOpen() {
        launch("-EncryptedMemoriesCancelledVideo")
        XCTAssertTrue(firstVideo.waitForHostedExistence())
        app.scrollIntoView(firstVideo)
        app.tapOnScreen(firstVideo)
        XCTAssertTrue(app.buttons["Close"].waitForHostedExistence(), "the viewer did not open")

        XCTAssertTrue(app.buttons["Try again"].waitForHostedExistence())
        XCTAssertTrue(app.staticTexts["viewer.playback.unknown"].exists)
    }

    func testFailedVideoWaitsForAConnectionWithoutOfferingRetry() {
        launch("-EncryptedMemoriesOfflineVideo")
        XCTAssertTrue(firstVideo.waitForHostedExistence())
        firstVideo.tap()

        XCTAssertTrue(app.staticTexts["Offline"].waitForHostedExistence())
        XCTAssertFalse(app.buttons["Try again"].exists)
    }

    /// The first preparation of the video fails for the network. The viewer asks again behind its loading indicator, so
    /// the network message never shows. The second failure is the one that the person sees, with Try again.
    func testANetworkFailureOfTheVideoIsAskedAgainSilentlyBeforeItShows() {
        launch("-EncryptedMemoriesVideoNetworkScenario")
        XCTAssertTrue(firstVideo.waitForHostedExistence(), "the library grid shows no video")
        app.scrollIntoView(firstVideo)
        app.tapOnScreen(firstVideo)

        XCTAssertTrue(
            app.buttons["Try again"].waitForHostedExistence(), "the video shows no failure after the repeat")
        XCTAssertTrue(
            app.staticTexts["viewer.playback.unknown"].exists,
            "the card does not show the failure of the second attempt")
        XCTAssertFalse(
            app.staticTexts["viewer.playback.networkUnavailable"].exists, "the network failure showed before the repeat"
        )
    }

    func testTheAlbumButtonOfTheViewerAddsTheOpenPhotoToAnAlbum() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        try app.visiblePhoto(beside: app.verticalTabColumn()).tap()

        let addToAlbum = app.buttons["Add to Album"].firstMatch
        XCTAssertTrue(addToAlbum.waitForHostedExistence(), "the viewer shows no album button")
        addToAlbum.tap()
        let album = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Fixture Album'")).firstMatch
        XCTAssertTrue(album.waitForHostedExistence(), "the album list did not open")
        XCTAssertTrue(album.isEnabled, "the photo is in the album before it was added")
        album.tap()
        XCTAssertTrue(wait(for: album, "exists == false", timeout: 20), "adding the photo did not close the album list")

        // The album list opens again and marks the album that already holds the photo.
        addToAlbum.tap()
        XCTAssertTrue(album.waitForHostedExistence())
        XCTAssertTrue(wait(for: album, "isEnabled == false"), "the album does not hold the photo")
    }

    func testTheGridContextMenuOpensAndCancelsTheAlbumPicker() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        try app.visiblePhoto(beside: app.verticalTabColumn()).pressForGridPhotoMenu()
        let addToAlbum = app.buttons["Add to Album"].firstMatch
        XCTAssertTrue(addToAlbum.waitForHostedExistence(), "the context menu has no album action")
        addToAlbum.tap()
        let cancel = app.barButton(titled: "Cancel")
        XCTAssertTrue(cancel.waitForHostedExistence(), "the album picker did not open")
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "Grid context menu album picker hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
        XCTAssertTrue(cancel.isHittable)
        let album = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Fixture Album'")).firstMatch
        XCTAssertTrue(album.waitForHostedExistence())
        let list = app.collectionViews.containing(NSPredicate(format: "label BEGINSWITH 'Fixture Album'")).firstMatch
        XCTAssertTrue(list.waitForHostedExistence())
        XCTAssertTrue(list.frame.contains(album.frame), "The first album must fit inside the context menu list")
        XCTAssertTrue(album.isHittable, "The first album must be directly tappable")
        cancel.tap()
        XCTAssertTrue(firstPhoto.waitForHostedExistence(), "Cancel did not return to the library")
    }

    func testAlbumPickerShowsItsFirstAlbumWithoutScrolling() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        try app.visiblePhoto(beside: app.verticalTabColumn()).tap()
        let addToAlbum = app.buttons["Add to Album"].firstMatch
        XCTAssertTrue(addToAlbum.waitForHostedExistence())
        addToAlbum.tap()
        let album = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Fixture Album'")).firstMatch
        XCTAssertTrue(album.waitForHostedExistence())
        let list = app.collectionViews.containing(NSPredicate(format: "label BEGINSWITH 'Fixture Album'")).firstMatch
        XCTAssertTrue(list.waitForHostedExistence())
        XCTAssertTrue(list.frame.contains(album.frame), "The first album must fit inside the visible list")
        XCTAssertTrue(album.isHittable, "The first album must be directly tappable")
        album.tap()
        XCTAssertTrue(wait(for: album, "exists == false", timeout: 20))
    }

    func testAlbumPickerShowsItsEmptyStateWithoutScrolling() throws {
        launch("-EncryptedMemoriesEmptyAlbumFixture")
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        try app.visiblePhoto(beside: app.verticalTabColumn()).tap()
        let addToAlbum = app.buttons["Add to Album"].firstMatch
        XCTAssertTrue(addToAlbum.waitForHostedExistence())
        addToAlbum.tap()
        let empty = app.staticTexts["No albums yet"]
        XCTAssertTrue(empty.waitForHostedExistence())
        let list = app.collectionViews.containing(.staticText, identifier: "No albums yet").firstMatch
        XCTAssertTrue(list.waitForHostedExistence())
        XCTAssertTrue(list.frame.contains(empty.frame), "The empty state must fit inside the visible list")
        XCTAssertTrue(empty.isHittable, "The empty state must be visible without scrolling")
    }

    func testSelectionToolbarShowsTheFirstAlbumWithoutScrolling() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        let column = try app.verticalTabColumn()
        app.barButton(titled: "Select").tap()
        try app.visiblePhoto(beside: column).tap()
        let addToAlbum = app.barButton(titled: "Add to Album")
        XCTAssertTrue(addToAlbum.waitForHostedExistence())
        addToAlbum.tap()
        let album = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Fixture Album'")).firstMatch
        XCTAssertTrue(album.waitForHostedExistence())
        let list = app.collectionViews.containing(NSPredicate(format: "label BEGINSWITH 'Fixture Album'")).firstMatch
        XCTAssertTrue(list.waitForHostedExistence())
        XCTAssertTrue(list.frame.contains(album.frame), "The first album must fit inside the visible selection list")
        XCTAssertTrue(album.isHittable, "The first album must be directly tappable")
        album.tap()
        XCTAssertTrue(wait(for: album, "exists == false", timeout: 20))
    }

    /// In landscape the album picker keeps a usable width, its Cancel button stays in the bar instead of an overflow
    /// menu, and the creation form keeps its Create & Add button in the bar. The photo is selected in portrait, where
    /// the bar helpers know every native tab layout; the selection stays when the device turns.
    func testAlbumPickerKeepsCancelAndCreateInTheBarInLandscape() throws {
        launch()
        // A teardown block also runs after a failed assertion, so later tests never start in landscape.
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        let column = try app.verticalTabColumn()
        app.barButton(titled: "Select").tap()
        try app.visiblePhoto(beside: column).tap()
        try XCTSkipUnless(app.turnWindow(to: .landscapeLeft), "The window stays in portrait")
        let addToAlbum = app.barButton(titled: "Add to Album")
        XCTAssertTrue(addToAlbum.waitForHostedExistence())
        addToAlbum.tap()
        let newAlbum = app.buttons["New Album"].firstMatch
        XCTAssertTrue(newAlbum.waitForHostedExistence(), "the album picker did not open")
        let list = app.collectionViews.containing(.button, identifier: "New Album").firstMatch
        XCTAssertTrue(list.waitForHostedExistence())
        attachScreen(named: "Landscape album picker")
        print("[Album landscape] window=\(app.windows.firstMatch.frame) list=\(list.frame)")
        XCTAssertGreaterThanOrEqual(list.frame.width, 300, "The picker must keep a usable width")
        let cancel = app.barButton(titled: "Cancel")
        XCTAssertTrue(cancel.exists && cancel.isHittable, "Cancel must stay directly in the bar")
        let album = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Fixture Album'")).firstMatch
        XCTAssertTrue(album.waitForHostedExistence(), "the picker shows no album")
        XCTAssertTrue(album.isHittable, "The first album must be directly tappable")

        newAlbum.tap()
        let create = app.barButton(titled: "Create & Add")
        XCTAssertTrue(create.waitForHostedExistence(), "the creation form did not open")
        attachScreen(named: "Landscape album creation form")
        XCTAssertTrue(create.isHittable, "Create & Add must stay directly in the bar")
    }

    private func attachScreen(named name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "\(name) hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
    }

    /// Every fixture photo is an edit with an original. The More menu shows the original, marks it with a badge, and
    /// returns to the edit. Move and Restore from the original each remove the edit from the source grid.
    func testTheViewerShowsTheOriginalOfAnEditedPhotoAndTheEditAgain() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        let photo = try app.visiblePhoto(beside: app.verticalTabColumn())
        let edit = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", photo.label)).firstMatch
        XCTAssertTrue(edit.exists)
        photo.tap()
        XCTAssertTrue(app.buttons["Close"].waitForHostedExistence(), "the viewer did not open")

        let more = app.openEditedPhotoMenu()
        let showOriginal = app.buttons["Show Original"]
        XCTAssertTrue(showOriginal.waitForHostedExistence(), "the More menu offers no Show Original")
        showOriginal.tap()

        let badge = app.descendants(matching: .any)["Showing the original"]
        XCTAssertTrue(badge.waitForHostedExistence(), "the original carries no badge")

        more.tap()
        let showEdited = app.buttons["Show Edited"]
        XCTAssertTrue(showEdited.waitForHostedExistence(), "the More menu offers no Show Edited")
        showEdited.tap()
        XCTAssertTrue(wait(for: badge, "exists == false", timeout: 10), "the edited version still carries the badge")

        more.tap()
        XCTAssertTrue(showOriginal.waitForHostedExistence())
        showOriginal.tap()
        XCTAssertTrue(badge.waitForHostedExistence())
        let trash = app.buttons["viewer.mutation"].firstMatch
        XCTAssertTrue(trash.waitForHostedExistence())
        trash.tap()
        let confirm = app.alerts.buttons["trash.confirmDelete"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence(timeout: XCUIApplication.dialogWaitTimeout))
        confirm.tap()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        XCTAssertTrue(edit.waitForHostedDisappearance(), "the edited photo is still in the library")

        XCTAssertTrue(app.buttons["Close"].firstMatch.waitForHostedDisappearance())
        let collections = try app.verifiedTab(titled: "Collections")
        collections.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars["Collections"].waitForHostedExistence())
        app.openRecentlyDeleted()
        XCTAssertTrue(edit.waitForHostedExistence(), "the edited photo is missing from Recently Deleted")
        edit.tap()
        _ = app.openEditedPhotoMenu()
        XCTAssertTrue(showOriginal.waitForHostedExistence())
        showOriginal.tap()
        XCTAssertTrue(badge.waitForHostedExistence())
        let restore = app.buttons["Restore"].firstMatch
        XCTAssertTrue(restore.waitForHostedExistence())
        restore.tap()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        XCTAssertTrue(edit.waitForHostedDisappearance(), "the edit is still in Recently Deleted after Restore")
    }

    func testSelectingPhotosShowsTheirActionsAndDoneEndsTheSelection() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        try zoomOut()
        let column = try app.verticalTabColumn()
        let select = app.buttons["Select"]
        XCTAssertTrue(select.waitForHostedExistence(), "Select must stay visible after zooming")
        select.tap()
        let selectedPhoto = try app.visiblePhoto(beside: column)
        selectedPhoto.tap()

        XCTAssertTrue(wait(for: selectedPhoto, "isSelected == true"), "the tapped photo is not selected")
        XCTAssertTrue(app.buttons["selection.favorite"].isEnabled)
        XCTAssertTrue(app.buttons["Share selected items"].waitForHostedExistence())
        XCTAssertTrue(app.buttons["selection.delete"].isEnabled)

        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Select"].waitForHostedExistence())
        XCTAssertTrue(wait(for: selectedPhoto, "isSelected == false"), "Done must clear the selection")
    }

    func testSelectionAppearsOnlyOnPhotoGrids() {
        launch()
        func capture(_ phase: String) {
            let ax = XCTAttachment(string: app.debugDescription)
            ax.name = "Grid selection AX " + phase
            ax.lifetime = .keepAlways
            add(ax)

            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = "Grid selection screen " + phase
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }

        func tapVisibleCenter(_ element: XCUIElement, name: String) -> Bool {
            XCTAssertTrue(element.exists, "\(name) must exist")
            guard element.exists else { return false }

            let frame = element.frame
            let window = app.windows.firstMatch.frame
            let center = CGPoint(x: frame.midX, y: frame.midY)
            let safePoint = !frame.isEmpty && window.contains(center)
            XCTAssertTrue(safePoint, "\(name) center must be inside the window")
            guard safePoint else { return false }

            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            return true
        }

        XCTAssertTrue(firstPhoto.waitForHostedExistence(), "Library grid must load")
        XCTAssertTrue(app.buttons["Select"].waitForHostedExistence(), "Library must offer Select")
        app.tab(titled: "Search").tap()

        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForHostedExistence(), "Search field must open")
        let keyboard = app.keyboards.firstMatch
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertFalse(keyboard.exists, "Search suggestions must appear before the keyboard")
        } else {
            XCTAssertTrue(keyboard.waitForHostedExistence(), "Search must show the keyboard")
        }

        XCTAssertTrue(app.staticTexts["For You"].waitForHostedExistence(), "Suggestions must be visible")
        XCTAssertTrue(firstPhoto.waitForHostedDisappearance(), "Suggestions must replace the grid")
        let suggestion = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Spring 2026'")
        ).firstMatch
        XCTAssertTrue(suggestion.waitForHostedExistence(), "Fixture suggestion must be present")
        capture("suggestions")
        XCTAssertFalse(app.buttons["Select"].exists, "Suggestions must not offer Select")

        guard tapVisibleCenter(suggestion, name: "Suggestion") else { return }
        XCTAssertTrue(firstPhoto.waitForHostedExistence(), "Suggestion must show a photo grid")
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertTrue(app.buttons["Select"].waitForHostedExistence(), "Result grid must offer Select")
        }
        capture("results")

        if UIDevice.current.userInterfaceIdiom == .phone {
            submitSearch(field, using: keyboard)
        }
        XCTAssertFalse(keyboard.exists, "The keyboard must not cover the Library tap")
        guard !keyboard.exists else { return }
        let library = app.tab(titled: "Library")
        if UIDevice.current.userInterfaceIdiom == .phone && !library.exists {
            // The compact search bar can replace the tabs until the user closes Search.
            tapSearchClose(field, keyboard: keyboard)
        } else {
            guard tapVisibleCenter(library, name: "Library tab") else { return }
        }
        XCTAssertTrue(field.waitForHostedDisappearance(), "Search field remains")
        XCTAssertTrue(firstPhoto.waitForHostedExistence(), "Library grid must return")
        let returnedTab = app.tab(titled: "Library")
        XCTAssertTrue(returnedTab.waitForHostedExistence(), "Library tab must return")
        XCTAssertTrue(
            returnedTab.isSelected || returnedTab.wait(for: \.isSelected, toEqual: true, timeout: hostedUIWaitLimit),
            "Library must be selected")

        let select = app.buttons["Select"]
        XCTAssertTrue(select.waitForHostedExistence(), "Library must still offer Select")
        guard tapVisibleCenter(select, name: "Select") else { return }
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForHostedExistence(), "Selection must offer Done")
        guard tapVisibleCenter(done, name: "Done") else { return }
        XCTAssertTrue(select.waitForHostedExistence(), "Done must end selection")
        capture("library")
    }

    func testTheLibraryTitleJumpsToAnEarlierYear() {
        launch("-EncryptedMemoriesOnThisDayFixture", "-EncryptedMemoriesFixtureToday", "2026-11-28")
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        openOnThisDayArea(in: app)
        let calendar = app.onThisDayCard(yearsAgo: 1)
        XCTAssertTrue(calendar.waitForHostedExistence())
        let visiblePeriod = app.buttons.matching(NSPredicate(format: "label ENDSWITH '2026'")).firstMatch
        XCTAssertTrue(visiblePeriod.waitForHostedExistence(), "The library title must show its visible month")
        visiblePeriod.tap()
        let year = app.buttons["2025"]
        XCTAssertTrue(year.waitForHostedExistence(), "The year menu must list earlier years")
        year.tap()
        let destination = app.buttons["November 2025"]
        XCTAssertTrue(destination.waitForHostedExistence(), "The mixed row must show the chosen year")
        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH 'Photo, ' AND label CONTAINS '2025'")).firstMatch
        XCTAssertTrue(photo.waitForHostedExistence(), "The first photo of the chosen year must be visible")
        XCTAssertTrue(calendar.exists, "The calendar must remain open after the jump")
        XCTAssertGreaterThan(photo.frame.midY, calendar.frame.maxY, "The calendar must not cover the target photo")
        app.tapOnScreen(photo)
        XCTAssertTrue(app.buttons["Close"].waitForHostedExistence(), "The target photo must open")
    }

    func testTabsSwitchToCollectionsBackToTheLibraryAndToSearch() {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())

        app.tab(titled: "Collections").tap()
        XCTAssertTrue(
            wait(for: firstPhoto, "exists == false", timeout: 20), "the library grid stays visible under Collections")

        app.tab(titled: "Library").tap()
        XCTAssertTrue(firstPhoto.waitForHostedExistence(), "the library did not return")

        // The search tab turns the tab bar into a search field, so it comes last.
        app.tab(titled: "Search").tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForHostedExistence(), "Search shows no search field")
    }

    func testSearchTabActivatesAndReturnsToLibrary() {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        let field = app.searchFields.firstMatch
        let keyboard = app.keyboards.firstMatch
        openSearch(field: field, keyboard: keyboard)
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertTrue(field.typeHostedText("alpha"))
            // Alpha is the January fixture section. The previous library grid stays mounted while search resolves.
            let matchingPhoto = app.buttons.matching(
                NSPredicate(format: "label BEGINSWITH %@", "Photo, Jan 12, 2026")
            ).firstMatch
            let showsMatchingPhoto = matchingPhoto.waitForHostedExistence()
            XCTAssertTrue(showsMatchingPhoto, "Search must show matching photos")
            guard showsMatchingPhoto else { return }
            app.pressOnScreen(matchingPhoto, forDuration: gridPhotoMenuPressDuration)
            let addToAlbum = app.buttons["Add to Album"].firstMatch
            XCTAssertTrue(addToAlbum.waitForHostedExistence(), "Holding a search result must open the photo menu")
            let viewerClose = app.buttons["viewer.originalAvailable"]
            XCTAssertFalse(viewerClose.exists, "Holding a search result must leave the viewer closed")
            addToAlbum.tap()
            let cancel = app.barButton(titled: "Cancel")
            XCTAssertTrue(cancel.waitForHostedExistence())
            cancel.tap()
            XCTAssertTrue(cancel.waitForHostedDisappearance())
            XCTAssertTrue(matchingPhoto.waitForHostedExistence())
            app.tapOnScreen(matchingPhoto)
            XCTAssertTrue(viewerClose.waitForHostedExistence(), "A short tap must open the viewer")
            viewerClose.tap()
            XCTAssertTrue(field.waitForHostedExistence())
        }
        if UIDevice.current.userInterfaceIdiom == .pad {
            let openScreenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            openScreenshot.name = "Search open with keyboard"
            openScreenshot.lifetime = .keepAlways
            add(openScreenshot)
            let valueBeforeOutsideTap = field.value as? String
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.6)).tap()
            XCTAssertTrue(keyboard.waitForHostedDisappearance(), "Outside tap must hide keyboard")
            XCTAssertTrue(field.exists, "Search field must remain after the outside tap")
            XCTAssertEqual(field.value as? String, valueBeforeOutsideTap, "Outside tap must not change the search text")
            XCTAssertFalse(app.buttons["Close"].exists, "Outside tap must not open the viewer")
            let search = app.tab(titled: "Search")
            XCTAssertTrue(search.exists && search.isSelected, "Search tab must remain selected after outside tap")
            let outsideScreenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            outsideScreenshot.name = "Search after outside tap"
            outsideScreenshot.lifetime = .keepAlways
            add(outsideScreenshot)
            let ax = XCTAttachment(string: app.debugDescription)
            ax.name = "Search dismissal hierarchy"
            ax.lifetime = .keepAlways
            add(ax)
            let library = app.tab(titled: "Library")
            XCTAssertTrue(library.exists, "Library tab must exist to end search")
            guard library.exists else { return }
            let frame = library.frame
            let window = app.windows.firstMatch.frame
            let point = CGPoint(x: frame.midX, y: frame.midY)
            let safePoint = !frame.isEmpty && window.contains(point)
            XCTAssertTrue(safePoint, "Library tap point must be inside the window")
            guard safePoint else { return }
            library.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(wait(for: library, "isSelected == true", timeout: 10), "Library must be selected")
        } else if UIDevice.current.userInterfaceIdiom == .phone {
            tapSearchClose(field, keyboard: keyboard)
        } else {
            XCTFail("Unsupported device idiom for search dismissal")
            return
        }
        XCTAssertTrue(firstPhoto.waitForHostedExistence(), "Library did not return")
        XCTAssertTrue(field.waitForHostedDisappearance(), "Search field remains")
        openSearch(field: field, keyboard: keyboard)
    }

    private func openSearch(field: XCUIElement, keyboard: XCUIElement) {
        app.tab(titled: "Search").tap()
        XCTAssertTrue(field.waitForHostedExistence(), "Search tab must show a search field")
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertTrue(app.tab(titled: "Library").exists, "The tab bar must stay visible when Search opens")
            XCTAssertFalse(keyboard.exists, "Search must show suggestions before opening the keyboard")
            field.tap()
        }
        XCTAssertTrue(keyboard.waitForHostedExistence(), "The search field must open the keyboard")
    }

    private func tapSearchClose(_ field: XCUIElement, keyboard: XCUIElement) {
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForHostedExistence(), "Native search Close must exist")
        XCTAssertEqual(app.buttons.matching(identifier: "Close").count, 1, "Close must be unique")
        let frame = close.frame
        let window = app.windows.firstMatch.frame
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let ax = XCTAttachment(string: app.debugDescription)
        ax.name = "Search close hierarchy"
        ax.lifetime = .keepAlways
        add(ax)
        XCTAssertTrue(!frame.isEmpty && window.contains(point), "Close center must be in the window")
        if keyboard.exists {
            XCTAssertFalse(keyboard.frame.contains(point), "Close center must be outside the keyboard")
        }
        XCTAssertFalse(field.frame.contains(point), "Close center must be outside the text field")
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func submitSearch(_ field: XCUIElement, using keyboard: XCUIElement) {
        // On first use, iOS can expose the Search key beneath the slide-to-type introduction.
        let introduction = app.otherElements["UIContinuousPathIntroductionView"]
        if introduction.exists {
            let proceed = introduction.buttons["Continue"]
            XCTAssertTrue(
                proceed.isHittable || proceed.wait(for: \.isHittable, toEqual: true, timeout: hostedUIWaitLimit),
                "The keyboard introduction needs a usable Continue button")
            proceed.tap()
            XCTAssertTrue(introduction.waitForHostedDisappearance(), "Keyboard introduction must close")
        }
        let submit = keyboard.buttons["Search"]
        XCTAssertTrue(submit.waitForHostedExistence(), "Keyboard Search must exist")
        let frame = submit.frame
        let submitCenter = CGPoint(x: frame.midX, y: frame.midY)
        if !frame.isEmpty && app.windows.firstMatch.frame.contains(submitCenter) {
            // A coordinate tap reaches the keyboard button where accessibility scroll-to-visible fails on the Duo.
            submit.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else {
            // No touch can reach the keyboard on a second display outside the window.
            field.typeText("\n")
        }
        XCTAssertTrue(keyboard.waitForHostedDisappearance(), "Keyboard must close")
    }

    /// The end of the search suggestions scrolls clear of the search field, so the Smart Search hint can be read
    /// with the keyboard up and with the keyboard down.
    func testTheSmartSearchHintScrollsAboveTheSearchField() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        app.tab(titled: "Search").tap()
        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForHostedExistence(), "Search shows no search field")
        // The fixture account has Smart Search off, so the hint ends the suggestions.
        let hint = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Turn on Smart Search'")).firstMatch
        XCTAssertTrue(hint.waitForHostedExistence(), "the suggestions show no Smart Search hint")

        // Recent searches fill the space above the keyboard on compact displays.
        let keyboard = app.keyboards.firstMatch
        for query in ["Spring", "Winter", "Summer"] {
            if !keyboard.exists { searchField.tap() }
            XCTAssertTrue(keyboard.waitForHostedExistence())
            XCTAssertTrue(searchField.typeHostedText(query), "The field must hold \(query) before the search is sent")
            submitSearch(searchField, using: keyboard)
            let clear = searchField.buttons.firstMatch
            XCTAssertTrue(clear.waitForHostedExistence())
            clear.tap()
            // A recorded query confirms both the text entry and the submit action.
            XCTAssertTrue(app.buttons[query].firstMatch.waitForHostedExistence(), "Missing recent search \(query)")
        }
        XCTAssertTrue(hint.waitForHostedExistence(), "the suggestions did not return after the searches")
        // The navigation bar can lose focus when clearing a submitted query or dragging a short list.
        let fieldAtTop = app.navigationBars.searchFields.firstMatch.exists
        func requireKeyboard() {
            if fieldAtTop && !keyboard.exists { searchField.tap() }
            XCTAssertTrue(keyboard.waitForHostedExistence(), "the keyboard is not up")
        }
        requireKeyboard()

        // On the unposed Duo outer display the system keyboard renders at y 722..967, wholly
        // below the 466x678 pt window on the inactive inner display; the suggestions fit the
        // viewport, so no scroll arms the dismissal and no drag inside the window reaches the
        // keyboard. The keyboard is in the window in the fully open pose.
        let windowFrame = app.windows.firstMatch.frame
        guard windowFrame.intersects(app.keyboards.firstMatch.frame) else {
            throw XCTSkip(
                "The keyboard \(NSCoder.string(for: app.keyboards.firstMatch.frame)) lies below the window "
                    + "\(NSCoder.string(for: windowFrame)) on the second display of the Duo; "
                    + "this run needs the fully open pose")
        }

        func checkHint() {
            XCTAssertTrue(searchField.exists && !searchField.frame.isEmpty)
            let frame = hint.frame
            XCTAssertTrue(!frame.isEmpty && app.liesOnScreenClearOfBars(frame), "The whole hint must be visible")
            if fieldAtTop {
                XCTAssertGreaterThanOrEqual(frame.minY, searchField.frame.maxY)
            } else {
                XCTAssertLessThanOrEqual(frame.maxY, searchField.frame.minY)
            }
        }

        scrollSuggestionsToTheEnd(hint)
        if fieldAtTop { requireKeyboard() }
        XCTAssertTrue(keyboard.exists && windowFrame.intersects(keyboard.frame), "The keyboard must be on screen")
        checkHint()

        // Drag down through the keyboard to dismiss it.
        let window = app.windows.firstMatch
        let top = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        top.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
        XCTAssertTrue(keyboard.waitForHostedDisappearance(), "the keyboard did not close")
        scrollSuggestionsToTheEnd(hint)
        XCTAssertFalse(keyboard.exists, "The second check needs the keyboard closed")
        checkHint()
    }

    private func scrollSuggestionsToTheEnd(_ hint: XCUIElement) {
        let start = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        // A second drag at the end must leave the hint at the same resting position after the bounce.
        var previous = CGRect.zero
        for _ in 0..<4 {
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -250)))
            guard hint.exists else {
                previous = .zero
                continue
            }
            let frame = hint.frame
            if !frame.isEmpty, frame == previous, app.windows.firstMatch.frame.contains(frame) { return }
            previous = frame
        }
        XCTFail("The Smart Search hint did not settle on screen at the end of the list")
    }

    func testReturningFromBackgroundRestoresTheViewerWithPreviewProtection() throws {
        launch("-EncryptedMemories.blurAppPreview", "YES")
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        try app.visiblePhoto(beside: app.verticalTabColumn()).tap()
        XCTAssertTrue(app.buttons["Close"].waitForHostedExistence())

        XCUIDevice.shared.press(.home)
        app.activate()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForHostedExistence())
        close.tap()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
    }

    func testReportingAProblemDoesNotRequireSavingAFileFirst() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        app.settingsButton.tap()
        let support = app.buttons["settings.support"]
        XCTAssertTrue(support.waitForHostedExistence())
        keepScreenshot("Settings with Support near the top")
        let about = app.buttons["settings.about"]
        app.scrollIntoView(about)
        XCTAssertTrue(about.waitForHostedExistence())
        about.tap()
        let name = app.staticTexts["Encrypted Memories"]
        XCTAssertTrue(name.waitForHostedExistence())
        keepScreenshot("About with the app icon")
        // The icon is decorative and has no accessibility element. Sample its teal background beside the title.
        let iconPoint = CGPoint(x: name.frame.minX - 20, y: name.frame.midY)
        let pixel = try app.screenshotPixel(at: iconPoint, in: app.windows.firstMatch.frame)
        XCTAssertGreaterThan(Int(pixel[1]) - Int(pixel[0]), 25, "About must show the app icon beside its name")
        let report = app.buttons["settings.reportBug"]
        let save = app.buttons["settings.saveSupportFile"]
        app.scrollIntoView(save)
        XCTAssertTrue(save.waitForHostedExistence())
        XCTAssertTrue(report.waitForHostedExistence())
        XCTAssertTrue(report.isEnabled)
        XCTAssertTrue(save.isEnabled)
        save.tap()
        let sharePreview = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", "Encrypted-Memories-Support")
        ).firstMatch
        XCTAssertTrue(sharePreview.waitForHostedExistence(), "The support file must open in the native share sheet")
        keepScreenshot("Support file share sheet")
        // The file preview is at the top of the native card. Tap outside the card without choosing an activity.
        sharePreview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: -72)).tap()
        XCTAssertTrue(sharePreview.waitForHostedDisappearance())
        XCTAssertTrue(report.waitForHostedExistence())
        keepScreenshot("Report a problem and save a support file")
    }

    func testPrivacyPreviewSwitchPersistsAfterClosingSettings() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        app.settingsButton.tap()
        app.buttons["Privacy"].tap()

        let previewSwitch = app.switches["Blur App Preview"]
        XCTAssertTrue(previewSwitch.waitForHostedExistence())
        let initialValue = try XCTUnwrap(previewSwitch.value as? String)
        XCTAssertEqual(initialValue, "1", "Blur App Preview defaults on")
        let changedValue = initialValue == "0" ? "1" : "0"
        previewSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(wait(for: previewSwitch, "value == '\(changedValue)'"))

        app.backButton(to: "Settings").tap()
        app.buttons["Done"].tap()
        app.settingsButton.tap()
        app.buttons["Privacy"].tap()
        let reopenedSwitch = app.switches["Blur App Preview"]
        XCTAssertEqual(reopenedSwitch.value as? String, changedValue)
        reopenedSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(wait(for: reopenedSwitch, "value == '\(initialValue)'"))
    }

    func testReselectingMapClosesTheClusterBeforeRestoringTheOpeningView() throws {
        launch("-EncryptedMemoriesMapFixture")
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        let mapTab = try app.verifiedTab(titled: "Map")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.frame.contains(mapTab.frame))
        let mapTabCenter = mapTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        mapTabCenter.tap()

        let pin = window.buttons["Photos, 2"].firstMatch
        XCTAssertTrue(pin.waitForHostedExistence(), "The map must frame the cluster")
        let openingFrame = pin.frame
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.35))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.55))
        start.press(
            forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(200), thenHoldForDuration: 0.2)
        let pannedFrame = pin.frame
        XCTAssertGreaterThan(abs(pannedFrame.midY - openingFrame.midY), 40, "Panning must move the cluster")

        app.tapOnScreen(pin)
        XCTAssertTrue(firstPhoto.waitForHostedExistence(), "The cluster must show its photos")
        mapTabCenter.tap()
        XCTAssertTrue(pin.waitForHostedExistence(), "Reselecting Map must close the cluster")
        XCTAssertEqual(pin.frame.midX, pannedFrame.midX, accuracy: 4)
        XCTAssertEqual(pin.frame.midY, pannedFrame.midY, accuracy: 4)

        mapTabCenter.tap()
        XCTAssertTrue(
            pin.wait(for: \.frame, toEqual: openingFrame, timeout: hostedUIWaitLimit),
            "The cluster must return to the opening view")
    }

    func testPrivacySwitchHidesTheMapTab() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        let geometry = XCTAttachment(string: app.debugDescription)
        geometry.name = "Map tab role and bar geometry"
        geometry.lifetime = .keepAlways
        add(geometry)
        let mapTab = try app.verifiedTab(titled: "Map")
        let libraryTab = try app.verifiedTab(titled: "Library")
        XCTAssertTrue(mapTab.exists)

        app.settingsButton.tap()
        app.buttons["Privacy"].tap()
        let mapSwitch = app.switches["Map and Places"]
        XCTAssertTrue(mapSwitch.waitForHostedExistence())
        XCTAssertEqual(mapSwitch.value as? String, "1")
        mapSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(wait(for: mapSwitch, "value == '0'"))
        app.backButton(to: "Settings").tap()
        app.buttons["Done"].tap()

        XCTAssertTrue(wait(for: mapTab, "exists == false", timeout: 20))
        XCTAssertTrue(libraryTab.exists)
    }

    func testRemoveLocationSwitchPersistsAfterClosingSettings() throws {
        launch()
        XCTAssertTrue(firstPhoto.waitForHostedExistence())
        app.settingsButton.tap()
        app.buttons["Privacy"].tap()

        let removeLocationSwitch = app.switches["Remove location when sharing"]
        XCTAssertTrue(removeLocationSwitch.waitForHostedExistence())
        let originalValue = try XCTUnwrap(removeLocationSwitch.value as? String)
        XCTAssertEqual(originalValue, "1", "Remove location when sharing defaults on")
        removeLocationSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let changedValue = originalValue == "0" ? "1" : "0"
        XCTAssertTrue(wait(for: removeLocationSwitch, "value == '\(changedValue)'"))

        app.backButton(to: "Settings").tap()
        app.buttons["Done"].tap()
        app.settingsButton.tap()
        app.buttons["Privacy"].tap()
        let reopenedSwitch = app.switches["Remove location when sharing"]
        XCTAssertEqual(reopenedSwitch.value as? String, changedValue)
        reopenedSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(wait(for: reopenedSwitch, "value == '\(originalValue)'"))
    }

    private func wait(for element: XCUIElement, _ predicate: String, timeout: TimeInterval = 5) -> Bool {
        element.wait(until: predicate, timeout: timeout) == .completed
    }

    /// Grid photos are accessibility elements named "Photo, <date>".
    private var firstPhoto: XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo, '")).firstMatch
    }

    /// Grid videos are named "Video, <date>".
    private var firstVideo: XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Video, '")).firstMatch
    }
}
