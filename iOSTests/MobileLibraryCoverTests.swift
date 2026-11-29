import SwiftUI
import UIKit
import XCTest

@testable import EncryptedMemoriesMobile

/// Every alert, dialog and sheet that a window shows over the library covers it, so a card video of On This Day stops.
/// The window reads them from UIKit, like the route gate does, instead of from a list of the screen's own sheets.
final class MobileLibraryCoverTests: XCTestCase {
    /// The alerts of the grid's context menu, the continued backup question and the failed revert are SwiftUI alerts.
    @MainActor func testAnAlertOverTheLibraryCoversIt() async throws {
        try await assertCovers(Color.clear.alert("Notice", isPresented: .constant(true)) { Button("OK") {} })
    }

    /// The backup settings and the album picker of the context menu are sheets.
    @MainActor func testASheetOverTheLibraryCoversIt() async throws {
        try await assertCovers(Color.clear.sheet(isPresented: .constant(true)) { Text("Sheet") })
    }

    @MainActor func testAConfirmationDialogOverTheLibraryCoversIt() async throws {
        try await assertCovers(
            Color.clear.confirmationDialog("Delete", isPresented: .constant(true)) { Button("Delete") {} })
    }

    @MainActor func testAWindowWithoutAPresentationLeavesTheLibraryUncovered() async throws {
        let (hosted, context) = try show(Color.clear)
        defer { hosted.close() }
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertFalse(context.presentsOverContent)
    }

    @MainActor private func assertCovers(
        _ content: some View, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let (hosted, context) = try show(content)
        defer {
            hosted.window.rootViewController?.presentedViewController?.dismiss(animated: false)
            hosted.close()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !context.presentsOverContent, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(
            context.presentsOverContent, "the presentation does not cover the library", file: file, line: line)
    }

    @MainActor private func show(_ content: some View) throws -> (HostedTestWindow, MobileSceneContext) {
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let hosted = HostedTestWindow(scene: scene)
        hosted.window.rootViewController = UIHostingController(rootView: content)
        hosted.window.makeKeyAndVisible()
        let context = MobileSceneContext()
        context.attach(window: hosted.window)
        return (hosted, context)
    }
}
