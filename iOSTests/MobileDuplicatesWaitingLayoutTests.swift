import PhotosCore
import SwiftUI
import UIKit
import UploadFeature
import XCTest

@testable import EncryptedMemoriesMobile
@testable import UploadCore

/// The shared waiting screen in real narrow iPad windows, including widths smaller than the app's normal column.
final class MobileDuplicatesWaitingLayoutTests: XCTestCase {
    @MainActor func testWaitingProgressFitsNarrowIPadWindows() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "this probe covers narrow iPad windows")
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let members = (0..<2).map { PhotoUID(volumeID: "fixture", nodeID: "waiting-\($0)") }
        for width in [CGFloat(240), 320, 480] {
            for scan in [true, false] {
                let finder = MobileFixtureDuplicates(
                    groups: [members], scanDelay: scan ? .seconds(30) : nil, rankDelay: .seconds(30))
                let model = ExactDuplicatesModel(finder: finder)
                let hosted = HostedTestWindow(scene: scene)
                defer { hosted.close() }
                let window = hosted.window
                window.frame = CGRect(x: 0, y: 0, width: width, height: 700)
                let host = UIHostingController(
                    rootView: ExactDuplicatesView(
                        model: model, route: .constant(ExactDuplicatesRoute()), confirmsMergeAll: .constant(false),
                        accent: .blue, tile: ExactDuplicateTileLayout(side: 104, cornerRadius: 8), item: { _ in nil },
                        thumbnails: ExactDuplicateThumbnails(read: { _ in nil }, load: { _ in }), libraryRevision: 0,
                        onOpen: { _, _, _ in }))
                window.rootViewController = host
                window.makeKeyAndVisible()
                _ = try await pollUntil { model.isCheckingGroups && (scan || model.rankingLine != nil) }
                XCTAssertTrue(model.isCheckingGroups)
                XCTAssertFalse(model.canMerge)
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertEqual(host.view.bounds.width, width)
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                let attachment = XCTAttachment(image: image)
                attachment.name = "duplicates-ipad-narrow-\(Int(width))-\(scan ? "scan" : "ranking")"
                attachment.lifetime = .keepAlways
                add(attachment)
                model.retire()
            }
        }
    }
}
