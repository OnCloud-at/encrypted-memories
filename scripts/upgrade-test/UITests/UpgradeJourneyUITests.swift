import CoreGraphics
import ImageIO
import XCTest

#if os(macOS)
    import AppKit
#endif

/// Drives the installed app. This target has no app dependency and cannot replace the historical app.
final class UpgradeJourneyUITests: XCTestCase {
    private lazy var app: XCUIApplication = {
        #if os(macOS)
            return XCUIApplication(url: URL(fileURLWithPath: ProcessInfo.processInfo.environment["UPGRADE_APP_PATH"]!))
        #else
            return XCUIApplication(bundleIdentifier: "at.oncloud.encryptedmemories.upgrade-test")
        #endif
    }()
    private static func switchIsEnabled(_ value: Any?) -> Bool {
        if let value = value as? String { return value == "1" }
        if let value, type(of: value) is NSNumber.Type, let number = value as? NSNumber {
            return number == NSNumber(value: 1)
        }
        return false
    }

    func testSwitchValueRequiresExactOne() {
        for value: Any in ["1", NSNumber(value: 1)] {
            XCTAssertTrue(Self.switchIsEnabled(value), "Enabled value rejected: \(value)")
        }
        let disabled: [Any?] = [
            "0", NSNumber(value: 0), nil, "01", "true", NSNumber(value: 2),
            NSNumber(value: 1.5), NSNull(), [1], NSObject(), 1, 1.0, true,
        ]
        for value in disabled {
            XCTAssertFalse(Self.switchIsEnabled(value), "Unexpected enabled value: \(String(describing: value))")
        }
    }

    #if os(iOS)
        func testOnlyAShortLivedNotificationCanInterruptTheJourney() {
            let banner = "NotificationShortLookView"
            for kind: XCUIElement.ElementType in [.alert, .dialog, .sheet, .other] {
                for id in ["", "kTCCServicePhotos-staged-alert", banner] {
                    for disappeared in [false, true] {
                        var waits: [TimeInterval] = []
                        let handled = TransientBanner.cleared(identifier: id, type: kind) { seconds in
                            waits.append(seconds)
                            return disappeared
                        }
                        let canWait = kind == .other && id == banner
                        XCTAssertEqual(waits, canWait ? [10] : [])
                        XCTAssertEqual(handled, canWait && disappeared)
                    }
                }
            }
        }
    #endif

    private var point: String { ProcessInfo.processInfo.environment["UPGRADE_POINT"]! }
    private var verifiesUpgrade: Bool { ProcessInfo.processInfo.environment["UPGRADE_PHASE"] == "verify" }

    /// A state that must come now ends its wait when the state holds; this bound only ends a wait whose state
    /// never comes. A loaded hosted runner (measured load average in the hundreds) then cannot fail a correct
    /// journey: the wait is a condition, not a fixed sleep.
    private static let mustAppearTimeout: TimeInterval = 60

    /// The bound for every FIRST-LAUNCH wait of the journey (library window, toolbar, first photo, account
    /// settings button). The wait ends as soon as the condition holds, so a long bound costs nothing on a good
    /// run; on a loaded hosted runner a first launch can take minutes. Waits inside a settled UI stay short.
    private static let firstLaunchTimeout: TimeInterval = 180

    /// The app-visible strings and identifiers this journey expects. This target has no app dependency, so it
    /// cannot look the strings up in the shipped bundle; each constant names its source key in the comment, and
    /// `ProjectHygieneTests.testUpgradeJourneyStringsMatchTheShippedCatalog` pins every constant to the value of
    /// that key in the app's string catalog, so a text change fails a pull request instead of the release gate.
    private enum JourneyStrings {
        /// `backup.phase_completed` (en) in Packages/EncryptedMemoriesKit/Sources/PhotosCore/Resources/Localizable.xcstrings.
        static let completedBackupHeadline = "All backed up"
        /// `settings.photos_backup_enable` (en), PhotosCore Localizable.xcstrings.
        static let enableBackup = "Enable Photos backup…"
        /// `settings.photos_backup_disable` (en), PhotosCore Localizable.xcstrings.
        static let turnOffBackup = "Turn off Photos backup"
        /// `mlsearch.status_ready` (en) with `mlsearch.product_name` (en), PhotosCore Localizable.xcstrings.
        static let smartSearchReady = "Smart Search is ready"
        /// `mlsearch.product_name` (en), PhotosCore Localizable.xcstrings.
        static let smartSearchProductName = "Smart Search"
        /// `toolbar.larger_thumbnails` (en) in App/Localizable.xcstrings.
        static let largerThumbnails = "Larger thumbnails"
        /// `library.title` (en), PhotosCore Localizable.xcstrings.
        static let libraryMenu = "Library"
        /// `settings.backup_tab` (en), PhotosCore Localizable.xcstrings.
        static let backupTab = "Backup"
        /// `a11y.photo` (en) plus the capture date, PhotosCore Localizable.xcstrings: "Photo, <date>".
        static let photoLabelPrefix = "Photo, "
        /// `library.account_settings` (en) in iOSApp/Localizable.xcstrings.
        static let accountSettings = "Proton Account and Settings"
        /// `tab.search` (en) in iOSApp/Localizable.xcstrings.
        static let searchTab = "Search"
        /// `tab.settings` (en) in iOSApp/Localizable.xcstrings; `sidebar.settings` (en) in App/Localizable.xcstrings.
        static let settingsTitle = "Settings"
        /// `action.done` (en), PhotosCore Localizable.xcstrings.
        static let done = "Done"
        /// Accessibility identifier of the Smart Search switch in MLSearchFeature, not a localized string.
        static let smartSearchToggle = "smartsearch.toggle"
        static let backupToggle = "backup.photos.toggle"
        /// `library.title_activity` (en), PhotosCore Localizable.xcstrings; the library title while it updates.
        static let libraryUpdatingTitle = "Library is updating"
    }

    /// XCTest can take a second to check even a condition that already holds.
    /// Keep the full wait for a slow transition.
    private static func waitUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval) -> Bool {
        if condition() { return true }
        // NSPredicate's block is non-escaping, so the closure travels in a reference box.
        final class ConditionBox {
            var condition: () -> Bool = { false }
        }
        let box = ConditionBox()
        box.condition = condition
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in box.condition() }, object: nil)
        // test-rule-exception: A UI test drives a separate process with no clock to inject, so this predicate expectation is the only wait for a compound element condition that waitForExistence cannot express.
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private static func appears(_ element: XCUIElement, timeout: TimeInterval = mustAppearTimeout) -> Bool {
        element.exists || element.waitForExistence(timeout: timeout)
    }

    /// False while the library shows its updating title; a nav-bar button can stay unhittable until then, and a
    /// tap issued then computes hit point {-1,-1} and lands nowhere.
    private func librarySettled() -> Bool {
        app.staticTexts
            .matching(NSPredicate(format: "label CONTAINS %@", JourneyStrings.libraryUpdatingTitle)).count == 0
    }

    /// Waits until `button` can receive a tap: it exists, is hittable and has a non-empty frame. The wait
    /// ends when that holds or after `timeout`; never after a fixed sleep. On the first attempt the full
    /// condition is required; later attempts accept a present control with a frame, because a loaded
    /// runner's accessibility snapshot can lag behind a tap that still lands (XCTest recomputes the hit
    /// point inside tap()).
    private func waitForTappable(
        _ button: XCUIElement, firstAttemptRequiresHittable: Bool = true,
        timeout: TimeInterval = UpgradeJourneyUITests.mustAppearTimeout
    ) -> Bool {
        Self.waitUntil(
            {
                button.exists && !button.frame.isEmpty
                    && (!firstAttemptRequiresHittable || button.isHittable)
            }, timeout: timeout)
    }

    /// Taps `button` once it can receive the tap, retrying at most `attempts` times with the condition
    /// re-checked before every attempt: a tap issued while the button is not hittable can compute hit
    /// point {-1,-1} and land nowhere, so the retry taps again after the condition holds. Fails naming
    /// what was missing when the bound ends every wait.
    private func tapWhenHittable(
        _ button: XCUIElement, name: String, timeout: TimeInterval = UpgradeJourneyUITests.mustAppearTimeout,
        attempts: Int = 3
    ) {
        var missing = ""
        for attempt in 1...attempts {
            // The first attempt waits for a fully tappable control with the short settled-UI bound; a retry
            // accepts a present control with a frame and the remaining (first-launch) bound, because a loaded
            // runner's accessibility snapshot can lag behind a tap that still lands.
            let attemptTimeout = attempt == 1 ? min(timeout, Self.mustAppearTimeout) : timeout
            if waitForTappable(button, firstAttemptRequiresHittable: attempt == 1, timeout: attemptTimeout) {
                button.tap()
                return
            }
            missing =
                "exists=\(button.exists), isHittable=\(button.isHittable), "
                + "frame empty=\(button.frame.isEmpty), library settled=\(librarySettled())"
        }
        XCTFail(
            "\(name) never became tappable within \(Int(timeout))s on any of the "
                + "\(attempts) attempts (last attempt saw: \(missing))")
    }

    private func hasSyntheticPixels(_ png: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return false }
        let width = 16
        var pixels = [UInt8](repeating: 0, count: width * width * 4)
        return pixels.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: width, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: width))
            var matching = 0
            for offset in stride(from: 0, to: buffer.count, by: 4) {
                let red = Int(buffer[offset])
                let green = Int(buffer[offset + 1])
                let blue = Int(buffer[offset + 2])
                if abs(green - 80) < 15 && abs(blue - 180) < 15 && (20...220).contains(red) {
                    matching += 1
                }
            }
            return matching > width * width / 2
        }
    }

    private func indexedSearchIsComplete(resultCount: Int, visiblePhotoPNG: Data) -> Bool {
        resultCount == 8 && hasSyntheticPixels(visiblePhotoPNG)
    }

    private func visiblePhoto(in photos: XCUIElementQuery) -> XCUIElement? {
        #if os(iOS)
            let window = app.windows.firstMatch.frame
            let top = app.navigationBars.allElementsBoundByIndex.map { $0.frame.maxY }.max() ?? window.minY
            return photos.allElementsBoundByIndex.first {
                !$0.frame.isEmpty && window.contains($0.frame) && $0.frame.minY > top
            }
        #else
            guard let windows = try? SettingsWindowPlacement.windows(), let pid = try? ownedProcessIdentifier(),
                let visible = try? SettingsWindowPlacement.visibleDisplay()
            else { return nil }
            return photos.allElementsBoundByIndex.first { photo in
                !photo.frame.isEmpty
                    && SettingsWindowPlacement.isClear(photo.frame, windows: windows, ownedPID: pid, visible: visible)
            }
        #endif
    }

    func testPendingSearchCannotUseTheRetainedLibrary() throws {
        let photo = try XCTUnwrap(
            Data(
                base64Encoded:
                    "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAKklEQVR4nGNQCNhCU8QwasGoBaMWjFowasGoBaMW"
                    + "jFowasGoBaMWDBULAFr4kD3OWQ/uAAAAAElFTkSuQmCC"))
        let pendingOverlay = try XCTUnwrap(
            Data(
                base64Encoded:
                    "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAJklEQVR4nO3NMQ0AAAwDoPo33arYsQQMkB6LQCAQ"
                    + "CAQCgUAg+BIMi1X0pjxKe0gAAAAASUVORK5CYII="))
        XCTAssertFalse(
            indexedSearchIsComplete(resultCount: 8, visiblePhotoPNG: pendingOverlay),
            "Eight retained accessibility elements beneath an opaque loading overlay are not completed results")
        XCTAssertTrue(indexedSearchIsComplete(resultCount: 8, visiblePhotoPNG: photo))
        for count in [0, 7, 9] {
            XCTAssertFalse(indexedSearchIsComplete(resultCount: count, visiblePhotoPNG: photo))
        }
    }

    #if os(iOS)
        private func visibleSearchControl(_ query: XCUIElementQuery) -> XCUIElement? {
            let window = app.windows.firstMatch
            guard window.exists else { return nil }
            let bounds = window.frame
            let visible = query.allElementsBoundByIndex.filter { control in
                let frame = control.frame
                return control.exists && !frame.isEmpty && bounds.contains(frame)
            }
            return visible.count == 1 ? visible[0] : nil
        }

        private func revealSearchControl(
            byTapping controls: XCUIElementQuery, until ready: @escaping () -> Bool
        ) -> Bool {
            for attempt in 0..<3 {
                var target: XCUIElement?
                guard
                    Self.waitUntil(
                        {
                            if ready() { return true }
                            target = self.visibleSearchControl(controls)
                            return target != nil
                        }, timeout: attempt == 0 ? Self.mustAppearTimeout : 5)
                else { return false }
                if ready() { return true }
                // The native Search transition can expose controls with invalid activation points.
                // A coordinate tap avoids querying hittability. The next UI state confirms that it landed.
                target?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                if Self.waitUntil(ready, timeout: 5) { return true }
            }
            return false
        }
    #endif

    /// Query the native search surface to prove that all eight saved index entries are usable.
    private func verifyIndexedSearchResults() throws {
        #if os(iOS)
            tapWhenHittable(app.navigationBars.buttons.firstMatch, name: "navigation back button")
            let done = app.buttons[JourneyStrings.done]
            XCTAssertTrue(Self.appears(done))
            tapWhenHittable(done, name: JourneyStrings.done)

            let tabs = app.tabBars.buttons.matching(identifier: JourneyStrings.searchTab)
            let fields = app.searchFields
            XCTAssertTrue(
                revealSearchControl(byTapping: tabs) { self.visibleSearchControl(fields) != nil },
                "The Search tab did not open a visible native search field")
            // A connected hardware keyboard shows no on-screen keyboard, so the field itself must hold the focus.
            // "hasKeyboardFocus" is the attribute that the element hierarchy prints as "Keyboard Focused".
            let focused = fields.matching(NSPredicate(format: "hasKeyboardFocus == true"))
            XCTAssertTrue(
                revealSearchControl(byTapping: fields) { self.visibleSearchControl(focused) != nil },
                "The native search field did not take the keyboard focus")
            let search = try XCTUnwrap(visibleSearchControl(fields), "The native search field is no longer visible")
        #else
            app.typeKey("w", modifierFlags: .command)
            let search = app.searchFields.firstMatch
            XCTAssertTrue(Self.appears(search), "The native search field is missing")
            try clickUncovered(search, name: "search field")
        #endif
        let query = "fixture query"
        search.typeText(query + "\n")
        #if os(macOS)
            // Return records the query. Leave the field so its Recent list cannot cover a result.
            search.typeKey(.tab, modifierFlags: [])
        #endif
        let results = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", JourneyStrings.photoLabelPrefix))
        let indexed = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                #if os(macOS)
                    guard search.exists, search.value as? String == query else { return false }
                #endif
                guard results.count == 8, let photo = self.visiblePhoto(in: results) else { return false }
                return self.indexedSearchIsComplete(
                    resultCount: results.count, visiblePhotoPNG: photo.screenshot().pngRepresentation)
            }, object: nil)
        let result = XCTWaiter.wait(for: [indexed], timeout: 60)
        for attachment in [XCTAttachment(screenshot: app.screenshot()), XCTAttachment(string: app.debugDescription)] {
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertEqual(result, .completed, "Expected eight search results and a visible synthetic photo")
    }

    #if os(macOS)
        func testForeignWindowDragUncoversOnlyTheTargetWithSafePressAndRelease() throws {
            let screen = CGRect(x: 0, y: 0, width: 1024, height: 768)
            let frame = CGRect(x: 232, y: 94, width: 560, height: 608)
            let tab = CGRect(x: 565, y: 126, width: 55, height: 56)
            let settings = SettingsWindowPlacement.Window(pid: 1, layer: 0, frame: frame)
            let dialog = SettingsWindowPlacement.Window(
                pid: 2, layer: 8, frame: CGRect(x: 382, y: 118, width: 260, height: 250))
            for layer in [0, 8] {
                let window = SettingsWindowPlacement.Window(pid: 2, layer: layer, frame: dialog.frame)
                XCTAssertEqual(SettingsWindowPlacement.obstacles([window], ownedPID: 1).count, 1)
            }
            for layer in [-1, 9, 20, 1000] {
                let surface = SettingsWindowPlacement.Window(pid: 2, layer: layer, frame: screen)
                XCTAssertTrue(SettingsWindowPlacement.obstacles([surface], ownedPID: 1).isEmpty)
            }
            XCTAssertTrue(SettingsWindowPlacement.obstacles([settings], ownedPID: 1).isEmpty)
            let transparent = SettingsWindowPlacement.Window(pid: 2, layer: 8, alpha: 0, frame: screen)
            let offscreen = SettingsWindowPlacement.Window(pid: 2, layer: 8, isOnscreen: false, frame: screen)
            XCTAssertTrue(SettingsWindowPlacement.obstacles([transparent, offscreen], ownedPID: 1).isEmpty)

            let usable = CGRect(x: 8, y: 32, width: 1008, height: 728)
            let front = SettingsWindowPlacement.Window(pid: 2, layer: 8, frame: dialog.frame, order: 0)
            let owned = SettingsWindowPlacement.Window(pid: 1, layer: 0, frame: frame, order: 1)
            let behind = SettingsWindowPlacement.Window(pid: 3, layer: 0, frame: screen, order: 2)
            XCTAssertEqual(
                SettingsWindowPlacement.covering(tab, windows: [front, owned, behind], ownedPID: 1),
                [dialog.frame],
                "Only foreign windows in front of the owned window cover it")
            let stack = [front, owned, behind]
            XCTAssertFalse(SettingsWindowPlacement.isClear(tab, windows: stack, ownedPID: 1, visible: usable))
            let clearTab = tab.offsetBy(dx: 120, dy: 0)
            XCTAssertTrue(
                SettingsWindowPlacement.isClear(clearTab, windows: stack, ownedPID: 1, visible: usable),
                "A window behind the app must not count as covering")
            let outside = CGRect(x: 900, y: 720, width: 20, height: 20)
            XCTAssertNil(SettingsWindowPlacement.covering(outside, windows: [owned], ownedPID: 1))
            let narrow = screen.insetBy(dx: 400, dy: 0)
            XCTAssertFalse(SettingsWindowPlacement.isClear(clearTab, windows: stack, ownedPID: 1, visible: narrow))
            let plan = try XCTUnwrap(
                SettingsWindowPlacement.plan(
                    window: frame, target: tab, screen: screen, obstacles: [dialog.frame],
                    titleBarObstacles: [dialog.frame]))
            XCTAssertFalse(dialog.frame.contains(plan.start), "The drag must not press the system window")
            XCTAssertFalse(dialog.frame.contains(plan.end), "The drag must not release over the system window")
            XCTAssertTrue(SettingsWindowPlacement.titleBar(of: frame).contains(plan.start))
            XCTAssertTrue(SettingsWindowPlacement.titleBar(of: plan.window).contains(plan.end))
            XCTAssertTrue(usable.contains(plan.target))
            XCTAssertFalse(plan.target.intersects(dialog.frame), "The complete tab must leave the dialog")
            XCTAssertEqual(
                plan.window.origin, CGPoint(x: 232, y: dialog.frame.maxY + SettingsWindowPlacement.clearance),
                "A position that keeps the whole window clear wins over a shorter shift")
            XCTAssertGreaterThanOrEqual(
                SettingsWindowPlacement.separation(plan.window, from: dialog.frame), SettingsWindowPlacement.clearance)
            let shortfall = plan.target.offsetBy(dx: 0, dy: -9)
            XCTAssertGreaterThanOrEqual(
                SettingsWindowPlacement.separation(shortfall, from: dialog.frame), 16,
                "A 9-point drag shortfall must leave the target at least 16 points outside the dialog")

            let button = CGRect(x: frame.minX + 28, y: frame.minY + 168, width: 400, height: 22)
            let lower = try XCTUnwrap(
                SettingsWindowPlacement.plan(
                    window: frame, target: button, screen: screen, obstacles: [dialog.frame],
                    titleBarObstacles: [dialog.frame]))
            XCTAssertEqual(lower.window.minY, dialog.frame.maxY + SettingsWindowPlacement.clearance)
            XCTAssertFalse(lower.target.intersects(dialog.frame))
            XCTAssertTrue(usable.contains(lower.target))
            XCTAssertTrue(usable.contains(SettingsWindowPlacement.titleBar(of: lower.window)))
            XCTAssertGreaterThan(lower.window.maxY, screen.maxY, "Only the window bottom may leave the display")

            let pillar = CGRect(x: 382, y: 0, width: 260, height: 768)
            let beside = try XCTUnwrap(
                SettingsWindowPlacement.plan(
                    window: frame, target: tab, screen: screen, obstacles: [pillar], titleBarObstacles: [pillar]))
            XCTAssertEqual(beside.target.minX, pillar.maxX + SettingsWindowPlacement.clearance)
            XCTAssertFalse(pillar.contains(beside.start))
            XCTAssertFalse(pillar.contains(beside.end))

            let releaseBlocker = CGRect(x: plan.end.x - 12, y: plan.end.y - 6, width: 24, height: 12)
            let safeRelease = try XCTUnwrap(
                SettingsWindowPlacement.plan(
                    window: frame, target: tab, screen: screen, obstacles: [dialog.frame],
                    titleBarObstacles: [dialog.frame, releaseBlocker]))
            XCTAssertFalse(releaseBlocker.contains(safeRelease.start))
            XCTAssertFalse(releaseBlocker.contains(safeRelease.end))

            // A system report can cover the tab and the middle half of the title bar at the same time.
            let largeScreen = CGRect(x: 0, y: 40, width: 2056, height: 1200)
            let settingsFrame = CGRect(x: 698, y: 408, width: 660, height: 608)
            let backup = CGRect(x: 1128.5, y: 440, width: 55, height: 56)
            let report = CGRect(x: 823, y: 205, width: 447, height: 400)
            let edge = try XCTUnwrap(
                SettingsWindowPlacement.plan(
                    window: settingsFrame, target: backup, screen: largeScreen, obstacles: [report],
                    titleBarObstacles: [report]))
            XCTAssertTrue(SettingsWindowPlacement.titleBar(of: settingsFrame).contains(edge.start))
            XCTAssertTrue(SettingsWindowPlacement.titleBar(of: edge.window).contains(edge.end))
            XCTAssertFalse(report.contains(edge.start))
            XCTAssertFalse(report.contains(edge.end))
            XCTAssertGreaterThanOrEqual(
                SettingsWindowPlacement.separation(edge.target, from: report), SettingsWindowPlacement.clearance)
            let controlsOnly = CGRect(x: 770, y: 205, width: 600, height: 400)
            XCTAssertNil(
                SettingsWindowPlacement.plan(
                    window: settingsFrame, target: backup, screen: largeScreen, obstacles: [controlsOnly],
                    titleBarObstacles: [controlsOnly]),
                "The drag cannot start on the window controls")

            XCTAssertNil(
                SettingsWindowPlacement.plan(
                    window: frame, target: tab, screen: screen, obstacles: [], titleBarObstacles: []))
            let docked = CGRect(x: 232, y: 300, width: 560, height: 608)
            let toggle = CGRect(x: 700, y: 740, width: 40, height: 22)
            let raised = try XCTUnwrap(
                SettingsWindowPlacement.plan(
                    window: docked, target: toggle, screen: screen, obstacles: [], titleBarObstacles: []))
            XCTAssertTrue(usable.contains(raised.target), "A target behind the Dock must move into the visible area")
            XCTAssertNil(
                SettingsWindowPlacement.plan(
                    window: frame, target: tab, screen: screen, obstacles: [screen], titleBarObstacles: []))
            XCTAssertNil(
                SettingsWindowPlacement.plan(
                    window: frame, target: tab, screen: screen, obstacles: [dialog.frame],
                    titleBarObstacles: [screen]))
        }

        func testFailureIssueCarriesTheAppHierarchy() {
            let issue = XCTIssue(type: .assertionFailure, compactDescription: "fixture failure")
            let recorded = Self.issue(issue, withHierarchy: "Window, title: 'Settings'")
            XCTAssertEqual(recorded.attachments.map(\.name), ["App UI hierarchy - failure"])
            XCTAssertEqual(recorded.attachments.first?.lifetime, .keepAlways)
            XCTAssertEqual(recorded.compactDescription, "fixture failure")
        }

        static func issue(_ issue: XCTIssue, withHierarchy hierarchy: String) -> XCTIssue {
            var issue = issue
            let attachment = XCTAttachment(string: hierarchy)
            attachment.name = "App UI hierarchy - failure"
            attachment.lifetime = .keepAlways
            issue.add(attachment)
            return issue
        }

        /// Every failing journey keeps the app hierarchy, including errors thrown before an assertion.
        override func record(_ issue: XCTIssue) {
            guard !recordsFailureHierarchy, ProcessInfo.processInfo.environment["UPGRADE_APP_PATH"] != nil,
                [.runningForeground, .runningBackground].contains(app.state)
            else { return super.record(issue) }
            recordsFailureHierarchy = true
            defer { recordsFailureHierarchy = false }
            super.record(Self.issue(issue, withHierarchy: app.debugDescription))
        }
    #endif

    #if os(macOS)
        private var recordsFailureHierarchy = false

        private func ownedProcessIdentifier() throws -> Int32 {
            let appPath = try XCTUnwrap(ProcessInfo.processInfo.environment["UPGRADE_APP_PATH"])
            let ownedURL = URL(fileURLWithPath: appPath).standardizedFileURL
            let instances = NSWorkspace.shared.runningApplications.filter {
                $0.bundleURL?.standardizedFileURL == ownedURL
            }
            guard instances.count == 1, let instance = instances.first else {
                throw SettingsWindowPlacement.failure("The exact owned app instance is missing or ambiguous")
            }
            return instance.processIdentifier
        }

        /// Clicks an owned control only while no foreign window covers it; it never sends input to that window.
        private func clickUncovered(_ control: XCUIElement, name: String) throws {
            guard
                SettingsWindowPlacement.isClear(
                    control.frame, windows: try SettingsWindowPlacement.windows(),
                    ownedPID: try ownedProcessIdentifier(),
                    visible: try SettingsWindowPlacement.visibleDisplay())
            else {
                throw SettingsWindowPlacement.failure(
                    "A foreign window, the menu bar or the Dock covers the \(name) control")
            }
            control.click()
        }

        /// Drags the owned window by an uncovered title-bar point until no foreign window covers the target.
        @MainActor
        private func uncover(
            _ target: XCUIElement, in window: XCUIElement, name: String, hittableTimeout: TimeInterval = 10
        ) throws {
            let pid = try ownedProcessIdentifier()
            let visible = try SettingsWindowPlacement.visibleDisplay()
            for attempt in 1...2 {
                let windows = try SettingsWindowPlacement.windows()
                let matches = windows.filter {
                    $0.pid == pid && $0.layer == 0 && SettingsWindowPlacement.sameFrame($0.frame, window.frame)
                }
                guard matches.count == 1, let ownWindow = matches.first else {
                    throw SettingsWindowPlacement.failure("CoreGraphics did not identify the exact owned window")
                }
                let obstacles = SettingsWindowPlacement.obstacles(windows, ownedPID: pid).filter {
                    $0.order < ownWindow.order
                }
                let covered = obstacles.contains(where: { $0.frame.intersects(target.frame) })
                guard covered || !visible.contains(target.frame) else { break }
                SettingsWindowPlacement.log(
                    "before \(name) placement \(attempt)", windows: windows, window: window, target: target)
                retainHierarchy("before \(name) placement \(attempt)")
                let titleBarObstacles = windows.filter {
                    $0.order < ownWindow.order && SettingsWindowPlacement.isObstacleSurface($0)
                }.map(\.frame)
                guard
                    let plan = SettingsWindowPlacement.plan(
                        window: window.frame, target: target.frame,
                        screen: visible, obstacles: obstacles.map(\.frame),
                        titleBarObstacles: titleBarObstacles)
                else {
                    throw SettingsWindowPlacement.failure(
                        "No uncovered title-bar point or unobstructed on-screen \(name) position is available")
                }
                let origin = window.coordinate(withNormalizedOffset: .zero)
                let start = origin.withOffset(
                    CGVector(dx: plan.start.x - window.frame.minX, dy: plan.start.y - window.frame.minY))
                let end = origin.withOffset(
                    CGVector(dx: plan.end.x - window.frame.minX, dy: plan.end.y - window.frame.minY))
                start.click(forDuration: 0.5, thenDragTo: end)
                // Let the accessibility frame catch up with the moved window before the next measurement.
                let settled = XCTNSPredicateExpectation(
                    predicate: NSPredicate { _, _ in
                        (try? SettingsWindowPlacement.windows())?.contains(where: {
                            $0.pid == pid && $0.layer == 0
                                && SettingsWindowPlacement.sameFrame($0.frame, window.frame)
                        }) ?? false
                    }, object: nil)
                _ = XCTWaiter.wait(for: [settled], timeout: 3)
                SettingsWindowPlacement.log(
                    "after \(name) drag \(attempt)", windows: try SettingsWindowPlacement.windows(), window: window,
                    target: target)
                retainHierarchy("after \(name) drag \(attempt)")
            }
            let uncovered = Self.waitUntil(
                {
                    guard target.exists, target.isHittable, let current = try? SettingsWindowPlacement.windows()
                    else { return false }
                    return SettingsWindowPlacement.isClear(
                        target.frame, windows: current, ownedPID: pid, visible: visible)
                }, timeout: hittableTimeout)
            guard uncovered else {
                throw SettingsWindowPlacement.failure("The \(name) control did not become uncovered and hittable")
            }
        }

        private func retainHierarchy(_ stage: String) {
            let attachment = XCTAttachment(string: app.debugDescription)
            attachment.name = "App UI hierarchy - placement - " + stage
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    #endif

    #if os(macOS)
        @MainActor
    #endif
    func testInstalledAppJourney() throws {
        continueAfterFailure = false
        #if os(iOS)
            addUIInterruptionMonitor(withDescription: "Unexpected system UI in the synthetic journey") { element in
                if TransientBanner.cleared(element) { return true }
                XCTFail("A system prompt or persistent notification blocked the offline upgrade journey")
                return false
            }
        #endif
        #if os(macOS)
            let arguments = try XCTUnwrap(
                ProcessInfo.processInfo.environment["UPGRADE_APP_ARGUMENTS"]?.data(using: .utf8),
                "The owned app launch arguments are missing")
            app.launchArguments = try JSONDecoder().decode([String].self, from: arguments)
            app.launch()
            app.menuBars.menuBarItems["Window"].click()
            app.menuItems[JourneyStrings.libraryMenu].click()
            let libraryWindow = app.windows.firstMatch
            let larger = app.buttons[JourneyStrings.largerThumbnails]
            let windowAppeared = Self.waitUntil(
                { libraryWindow.exists && !libraryWindow.frame.isEmpty }, timeout: Self.firstLaunchTimeout)
            XCTAssertTrue(
                windowAppeared && Self.appears(larger, timeout: Self.firstLaunchTimeout),
                "The Library window or its toolbar never appeared after the Window menu click within "
                    + "\(Int(Self.firstLaunchTimeout))s: window exists=\(libraryWindow.exists), "
                    + "window frame empty=\(libraryWindow.frame.isEmpty), "
                    + "toolbar button exists=\(larger.exists)")
            // First in-window tap after launch: wait until the button can receive the tap, then keep the
            // placement check of clickUncovered.
            XCTAssertTrue(
                waitForTappable(larger, timeout: Self.firstLaunchTimeout),
                "The \(JourneyStrings.largerThumbnails) button never became tappable: exists=\(larger.exists), "
                    + "isHittable=\(larger.isHittable), frame empty=\(larger.frame.isEmpty), "
                    + "library settled=\(librarySettled())")
            try clickUncovered(larger, name: JourneyStrings.largerThumbnails)
        #else
            app.activate()
        #endif
        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", JourneyStrings.photoLabelPrefix)).firstMatch
        XCTAssertTrue(
            photo.waitForExistence(timeout: Self.firstLaunchTimeout),
            "The saved account did not open its library within \(Int(Self.firstLaunchTimeout))s: "
                + "photo exists=\(photo.exists), frame empty=\(photo.frame.isEmpty)")
        if point.hasPrefix("thumbnail.") {
            if verifiesUpgrade {
                let photos = app.descendants(matching: .any)
                    .matching(NSPredicate(format: "label BEGINSWITH %@", JourneyStrings.photoLabelPrefix))
                let visiblePhoto = try XCTUnwrap(
                    self.visiblePhoto(in: photos), "No complete photo tile is visible below the navigation bar")
                let rendered = XCTNSPredicateExpectation(
                    predicate: NSPredicate { _, _ in
                        self.hasSyntheticPixels(visiblePhoto.screenshot().pngRepresentation)
                    },
                    object: nil)
                let result = XCTWaiter.wait(for: [rendered], timeout: 60)
                for screenshot in [app.screenshot(), visiblePhoto.screenshot()] {
                    let attachment = XCTAttachment(screenshot: screenshot)
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                XCTAssertEqual(result, .completed, "The thumbnail did not render after the upgrade")
            }
            return
        }
        #if os(iOS)
            let title = point.hasPrefix("backup.") ? JourneyStrings.backupTab : JourneyStrings.smartSearchProductName
            let feature = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title + ",")).firstMatch
            let settingsButton = app.buttons[JourneyStrings.accountSettings]
            let settingsBar = app.navigationBars[JourneyStrings.settingsTitle]
            let window = app.windows.firstMatch
            let settingsOpened = { settingsBar.exists || feature.exists }
            // XCTest can record an issue while probing the button's activation point.
            // A coordinate tap can still miss when system UI briefly covers the button.
            for attempt in 0..<3 {
                let ready = Self.waitUntil(
                    {
                        if settingsOpened() { return true }
                        guard settingsButton.exists, window.exists else { return false }
                        let frame = settingsButton.frame
                        return !frame.isEmpty && window.frame.contains(frame)
                    }, timeout: attempt == 0 ? Self.firstLaunchTimeout : 5)
                if settingsOpened() { break }
                XCTAssertTrue(ready, "The Settings button did not appear inside the Library window")
                settingsButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                if Self.waitUntil(settingsOpened, timeout: 5) { break }
            }
            XCTAssertTrue(Self.appears(feature))
            tapWhenHittable(feature, name: title + " settings row")
        #else
            app.typeKey(",", modifierFlags: .command)
            let settings = app.windows[JourneyStrings.settingsTitle]
            XCTAssertTrue(Self.appears(settings), "The Settings window is missing")
            // A foreign window can cover the window center; uncover() requires the tab itself to be hittable.
            XCTAssertTrue(
                Self.waitUntil({ settings.exists && !settings.frame.isEmpty }, timeout: Self.mustAppearTimeout),
                "The Settings window did not appear with a non-empty frame: exists=\(settings.exists), "
                    + "frame empty=\(settings.frame.isEmpty)")
            let title = point.hasPrefix("backup.") ? JourneyStrings.backupTab : JourneyStrings.smartSearchProductName
            let tab = settings.toolbars.buttons[title]
            XCTAssertTrue(Self.appears(tab))
            // A system dialog can cover the tab itself. Wait for its geometry before moving Settings.
            // Only uncover can require a hit point, after moving the owned window away from the dialog.
            XCTAssertTrue(
                Self.waitUntil({ tab.exists && !tab.frame.isEmpty }, timeout: Self.mustAppearTimeout),
                "The \(title) tab has no usable frame: exists=\(tab.exists), "
                    + "frame empty=\(tab.frame.isEmpty)")
            let acknowledged = {
                if title == JourneyStrings.backupTab {
                    return settings.switches[JourneyStrings.backupToggle].exists
                        || settings.buttons[JourneyStrings.enableBackup].exists
                        || settings.buttons[JourneyStrings.turnOffBackup].exists
                }
                return settings.switches[JourneyStrings.smartSearchToggle].exists
            }
            app.activate()
            var placementError: Error?
            do {
                try SettingsPaneTestSupport.select(
                    title,
                    click: {
                        guard placementError == nil else { return }
                        do {
                            try self.uncover(
                                tab, in: settings, name: title + " tab", hittableTimeout: Self.mustAppearTimeout)
                            tab.click()
                        } catch { placementError = error }
                    },
                    isAcknowledged: { placementError == nil && acknowledged() },
                    waitForAcknowledgement: {
                        guard placementError == nil else { return false }
                        return Self.waitUntil(acknowledged, timeout: 10)
                    })
            } catch { throw placementError ?? error }

        #endif
        if point.hasPrefix("backup.") {
            let toggle = app.switches[JourneyStrings.backupToggle]
            let enable = app.buttons[JourneyStrings.enableBackup]
            let turnOff = app.buttons[JourneyStrings.turnOffBackup]
            let historicalControl = verifiesUpgrade ? turnOff : enable
            XCTAssertTrue(
                Self.waitUntil({ toggle.exists || historicalControl.exists }, timeout: Self.mustAppearTimeout),
                "The Photos backup control is missing")
            if verifiesUpgrade {
                if toggle.exists {
                    XCTAssertTrue(Self.switchIsEnabled(toggle.value), "The saved backup preference was lost")
                } else {
                    XCTAssertTrue(turnOff.exists, "The saved backup preference was lost")
                }
                let settled = app.staticTexts[JourneyStrings.completedBackupHeadline]
                XCTAssertTrue(Self.appears(settled, timeout: 180), "Backup remains unfinished after the upgrade")
            } else {
                if toggle.exists {
                    XCTAssertEqual(String(describing: toggle.value ?? ""), "0", "Backup must start off before consent")
                }
                #if os(macOS)
                    let control = toggle.exists ? toggle : enable
                    try uncover(
                        control, in: app.windows[JourneyStrings.settingsTitle], name: control.label)
                    control.click()
                #else
                    if toggle.exists {
                        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
                    } else {
                        enable.tap()
                    }
                #endif
            }
        } else {
            let toggle = app.switches[JourneyStrings.smartSearchToggle]
            XCTAssertTrue(Self.appears(toggle))
            if verifiesUpgrade {
                XCTAssertTrue(Self.switchIsEnabled(toggle.value), "The saved Smart Search preference was lost")
                XCTAssertTrue(
                    Self.appears(app.staticTexts[JourneyStrings.smartSearchReady], timeout: 180),
                    "Smart Search did not resume its download and index")
                try verifyIndexedSearchResults()
            } else {
                #if os(macOS)
                    try uncover(
                        toggle, in: app.windows[JourneyStrings.settingsTitle],
                        name: JourneyStrings.smartSearchProductName + " switch")
                    toggle.click()
                #else
                    toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
                #endif
            }
        }
    }
}

#if os(macOS)
    enum SettingsWindowPlacement {
        struct Window {
            var pid: Int32
            var layer: Int
            var alpha: Double = 1
            var isOnscreen: Bool = true
            var frame: CGRect
            var order: Int = 0
            var owner: String = "unavailable"
        }

        struct Drag {
            var start: CGPoint
            var end: CGPoint
            var window: CGRect
            var target: CGRect
        }

        static func isObstacleSurface(_ window: Window) -> Bool {
            window.isOnscreen && window.alpha > 0 && window.layer >= 0
                && window.layer <= Int(CGWindowLevelForKey(.modalPanelWindow))
        }

        static func obstacles(_ windows: [Window], ownedPID: Int32) -> [Window] {
            windows.filter { $0.pid != ownedPID && isObstacleSurface($0) }
        }

        /// The main display area without the menu bar and Dock, in CoreGraphics top-left coordinates.
        static func visibleDisplay() throws -> CGRect {
            guard let screen = NSScreen.screens.first else { throw failure("AppKit reports no display") }
            let visible = screen.visibleFrame
            return CGRect(
                x: visible.minX, y: screen.frame.maxY - visible.maxY, width: visible.width, height: visible.height)
        }

        /// Foreign obstacles in front of the frontmost owned normal window that contains the target centre;
        /// nil when no owned window contains it. Windows behind the app never count as covering it.
        static func covering(_ target: CGRect, windows: [Window], ownedPID: Int32) -> [CGRect]? {
            let centre = CGPoint(x: target.midX, y: target.midY)
            guard
                let owner = windows.filter({ $0.pid == ownedPID && $0.layer == 0 && $0.frame.contains(centre) })
                    .min(by: { $0.order < $1.order })
            else { return nil }
            return obstacles(windows, ownedPID: ownedPID).filter { $0.order < owner.order }.map(\.frame)
        }

        static func isClear(_ target: CGRect, windows: [Window], ownedPID: Int32, visible: CGRect) -> Bool {
            guard !target.isEmpty, visible.contains(target),
                let covering = covering(target, windows: windows, ownedPID: ownedPID)
            else { return false }
            return !covering.contains(where: { $0.intersects(target) })
        }

        /// A window drag moves the window a few points less than the pointer; hosted runs measured up to 9 points.
        /// This distance keeps every target at least 16 points outside an obstacle after such a shortfall.
        static let clearance: CGFloat = 32

        static func sameFrame(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
            abs(lhs.minX - rhs.minX) < 2 && abs(lhs.minY - rhs.minY) < 2
                && abs(lhs.width - rhs.width) < 2 && abs(lhs.height - rhs.height) < 2
        }

        static func titleBar(of window: CGRect) -> CGRect {
            CGRect(x: window.minX, y: window.minY, width: window.width, height: 32)
        }

        /// Distance by which `rect` lies outside `obstacle` along the best separating axis; negative when they overlap.
        static func separation(_ rect: CGRect, from obstacle: CGRect) -> CGFloat {
            max(
                rect.minX - obstacle.maxX, obstacle.minX - rect.maxX,
                rect.minY - obstacle.maxY, obstacle.minY - rect.maxY)
        }

        /// Find the widest strip of the title bar that is free at both ends of a drag.
        /// Leave the window controls on the left and the resize area at the right edge alone.
        private static func dragOffset(
            from window: CGRect, to moved: CGRect, usable: CGRect, blocked: [CGRect]
        ) -> CGFloat? {
            var left = max(96, usable.minX - window.minX)
            let right = min(window.width - 24, usable.maxX - window.minX)
            var masks: [CGRect] = []
            for frame in [window, moved] {
                let y = frame.minY + 12
                guard y >= usable.minY, y < usable.maxY else { return nil }
                for obstacle in blocked {
                    let mask = obstacle.insetBy(dx: -8, dy: -8)
                    if mask.minY <= y && y <= mask.maxY {
                        masks.append(mask.offsetBy(dx: -frame.minX, dy: 0))
                    }
                }
            }
            var best: CGFloat?
            var width: CGFloat = 0
            func consider(upTo end: CGFloat) {
                if end - left > width {
                    width = end - left
                    best = left + width / 2
                }
            }
            for mask in masks.sorted(by: { $0.minX < $1.minX }) {
                consider(upTo: min(right, mask.minX))
                left = max(left, mask.maxX)
            }
            consider(upTo: right)
            return best
        }

        /// Plans a drag that moves a covered target at least `clearance` away from every obstacle. It prefers
        /// positions where the whole window keeps that distance, and otherwise the shortest move that clears the
        /// target. The title bar and the target stay in the visible display area without the menu bar and Dock;
        /// only the bottom of the window may leave it. Press and release avoid every window in front of the
        /// owned window and every obstacle.
        static func plan(
            window: CGRect, target: CGRect, screen: CGRect,
            obstacles: [CGRect], titleBarObstacles: [CGRect]
        ) -> Drag? {
            let usable = CGRect(
                x: screen.minX + 8, y: screen.minY + 32, width: screen.width - 16, height: screen.height - 40)
            guard !window.isEmpty, !target.isEmpty,
                obstacles.contains(where: { $0.intersects(target) }) || !usable.contains(target)
            else { return nil }
            let offset = CGPoint(x: target.minX - window.minX, y: target.minY - window.minY)
            var xs = [window.minX, usable.maxX - window.width, usable.minX]
            var ys = [window.minY, usable.minY]
            for obstacle in obstacles {
                xs += [
                    obstacle.maxX + clearance, obstacle.minX - clearance - window.width,
                    obstacle.maxX + clearance - offset.x, obstacle.minX - clearance - target.width - offset.x,
                ]
                ys += [
                    obstacle.maxY + clearance, obstacle.minY - clearance - window.height,
                    obstacle.maxY + clearance - offset.y, obstacle.minY - clearance - target.height - offset.y,
                ]
            }
            let candidates = ys.flatMap { y in xs.map { x in CGPoint(x: x, y: y) } }.sorted {
                let left = hypot($0.x - window.minX, $0.y - window.minY)
                let right = hypot($1.x - window.minX, $1.y - window.minY)
                return left != right ? left < right : ($0.y, $0.x) < ($1.y, $1.x)
            }
            let blocked = obstacles + titleBarObstacles
            for wholeWindowClear in [true, false] {
                for origin in candidates {
                    let moved = CGRect(origin: origin, size: window.size)
                    let movedTarget = target.offsetBy(dx: origin.x - window.minX, dy: origin.y - window.minY)
                    guard moved.minX >= usable.minX, moved.maxX <= usable.maxX,
                        usable.contains(titleBar(of: moved)), usable.contains(movedTarget),
                        obstacles.allSatisfy({ separation(movedTarget, from: $0) >= clearance }),
                        !wholeWindowClear || obstacles.allSatisfy({ separation(moved, from: $0) >= clearance }),
                        let x = dragOffset(from: window, to: moved, usable: usable, blocked: blocked)
                    else { continue }
                    return Drag(
                        start: CGPoint(x: window.minX + x, y: window.minY + 12),
                        end: CGPoint(x: moved.minX + x, y: moved.minY + 12), window: moved, target: movedTarget)
                }
            }
            return nil
        }

        static func windows() throws -> [Window] {
            guard let records = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
            else { throw failure("CoreGraphics could not list on-screen windows") }
            return try records.enumerated().map { index, record in
                guard let pid = record[kCGWindowOwnerPID as String] as? NSNumber,
                    let layer = record[kCGWindowLayer as String] as? NSNumber,
                    let alpha = record[kCGWindowAlpha as String] as? NSNumber,
                    let onScreen = record[kCGWindowIsOnscreen as String] as? Bool,
                    let bounds = record[kCGWindowBounds as String] as? NSDictionary,
                    let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
                else { throw failure("CoreGraphics returned incomplete window geometry") }
                return Window(
                    pid: pid.int32Value, layer: layer.intValue, alpha: alpha.doubleValue,
                    isOnscreen: onScreen, frame: frame, order: index,
                    owner: record[kCGWindowOwnerName as String] as? String ?? "unavailable")
            }
        }

        static func log(_ stage: String, windows: [Window], window: XCUIElement, target: XCUIElement) {
            let facts: [String: Any] = [
                "stage": stage, "windowFrame": NSStringFromRect(window.frame),
                "point": ProcessInfo.processInfo.environment["UPGRADE_POINT"] ?? "",
                "phase": ProcessInfo.processInfo.environment["UPGRADE_PHASE"] ?? "",
                "targetFrame": NSStringFromRect(target.frame), "targetIsHittable": target.isHittable,
                "onScreenWindowsFrontToBack": windows.map {
                    [
                        "frontToBackIndex": $0.order, "ownerPID": $0.pid, "ownerName": $0.owner,
                        "layer": $0.layer, "alpha": $0.alpha, "isOnscreen": $0.isOnscreen,
                        "bounds": [
                            "X": $0.frame.minX, "Y": $0.frame.minY,
                            "Width": $0.frame.width, "Height": $0.frame.height,
                        ],
                    ] as [String: Any]
                },
            ]
            let data = try! JSONSerialization.data(withJSONObject: facts, options: [.sortedKeys])
            print("SETTINGS_DIAGNOSTIC " + String(decoding: data, as: UTF8.self))
        }

        static func failure(_ message: String) -> NSError {
            NSError(domain: "SettingsWindowPlacement", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
#endif
