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
