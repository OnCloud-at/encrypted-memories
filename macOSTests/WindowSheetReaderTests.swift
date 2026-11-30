import AppKit
import XCTest

/// The library window reports every alert, dialog and sheet of its own, so On This Day stops a card video under it.
@MainActor
final class WindowSheetReaderTests: XCTestCase {
    func testASheetOfTheWindowIsReportedUntilItsLastSheetEnds() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var reports: [Bool] = []
        let reader = WindowSheetReader.ReaderView()
        reader.onChange = { reports.append($0) }

        window.contentView = reader
        XCTAssertEqual(reports, [false], "a window without a sheet must report no sheet when the reader arrives")

        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
            defer: false)
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet, completionHandler: nil)
        try await waitUntil { reports.last == true }
        XCTAssertEqual(reports.last, true, "the sheet was not reported")

        window.endSheet(sheet)
        try await waitUntil { reports.last == false }
        XCTAssertEqual(reports.last, false, "the end of the sheet was not reported")
    }

    func testAnotherWindowsSheetIsNotReported() async throws {
        _ = NSApplication.shared
        let library = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered,
            defer: false)
        let other = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered,
            defer: false)
        for window in [library, other] { window.isReleasedWhenClosed = false }
        defer { [library, other].forEach { $0.close() } }
        var reports: [Bool] = []
        let reader = WindowSheetReader.ReaderView()
        reader.onChange = { reports.append($0) }
        library.contentView = reader

        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
            defer: false)
        sheet.isReleasedWhenClosed = false
        other.beginSheet(sheet, completionHandler: nil)
        try await Task.sleep(for: .milliseconds(300))
        other.endSheet(sheet)

        XCTAssertEqual(reports, [false])
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }
}

/// A context menu, a pull-down menu or a popover of the key window covers its content; a menu of the menu bar does not.
@MainActor
final class WindowMenuReaderTests: XCTestCase {
    func testAMenuOfTheKeyWindowIsReportedUntilItEnds() async throws {
        let (window, reports) = try showKeyWindow()
        defer { window.close() }
        let menu = NSMenu(title: "Context")

        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        try await waitUntil { reports.values.last == true }
        XCTAssertEqual(reports.values.last, true, "the context menu was not reported")

        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        try await waitUntil { reports.values.last == false }
        XCTAssertEqual(reports.values.last, false, "the end of the context menu was not reported")
    }

    /// Each end belongs to its own menu: the end of a menu that opened in another window, or that never opened here,
    /// does not end the menu of this window.
    func testOnlyTheEndOfThisWindowsMenuEndsIt() async throws {
        let (window, reports) = try showKeyWindow()
        defer { window.close() }
        let menu = NSMenu(title: "Context")

        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        try await waitUntil { reports.values.last == true }
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: NSMenu(title: "Elsewhere"))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(reports.values, [true], "the end of another menu ended this window's menu")

        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        try await waitUntil { reports.values.last == false }
        XCTAssertEqual(reports.values, [true, false], "the end of this window's menu was not reported")
    }

    func testAMenuWhileAnotherWindowIsKeyIsNotReported() async throws {
        let (window, reports) = try showKeyWindow()
        defer { window.close() }
        (window.contentView as? WindowSheetReader.ReaderView)?.isKeyWindow = { _ in false }

        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: NSMenu(title: "Context"))
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(reports.values, [], "a menu of another window covered this one")
    }

    func testAMenuOfTheMenuBarIsNotReported() async throws {
        let mainMenu = NSMenu(title: "Main")
        let file = NSMenu(title: "File")
        let item = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        item.submenu = file
        mainMenu.addItem(item)

        XCTAssertTrue(WindowSheetReader.ReaderView.belongsToMenuBar(file, mainMenu: mainMenu))
        XCTAssertTrue(WindowSheetReader.ReaderView.belongsToMenuBar(mainMenu, mainMenu: mainMenu))
        XCTAssertFalse(WindowSheetReader.ReaderView.belongsToMenuBar(NSMenu(title: "Context"), mainMenu: mainMenu))
        XCTAssertFalse(WindowSheetReader.ReaderView.belongsToMenuBar(nil, mainMenu: mainMenu))
    }

    private final class Reports { var values: [Bool] = [] }

    private func showKeyWindow() throws -> (NSWindow, Reports) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let reports = Reports()
        let reader = WindowSheetReader.ReaderView()
        reader.onMenuChange = { reports.values.append($0) }
        // A test host cannot make a window key; the reader asks its window through this one seam.
        reader.isKeyWindow = { $0 === window }
        window.contentView = reader
        return (window, reports)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }
}
