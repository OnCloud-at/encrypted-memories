import AVFoundation
import AVKit
import Observation
import PhotoViewerCore
import PhotosCore
import SwiftUI
import UIKit
import XCTest

@testable import EncryptedMemoriesMobile

/// Injects the system's arrangement fact through the production cover. This verifies the player's owner and hierarchy,
/// not the native geometry of a Device Hub pose. The playback uses a local, playable stream. The person comes from a
/// photo with hidden controls, and a video page without a player has no tap that shows them.
final class MobileViewerVideoControlsTests: XCTestCase {
    @MainActor func testTheVideoKeepsOnePlayingStreamThroughArrangementChanges() async throws {
        let clip = try await MobileFixturePlayableClip.make()
        defer { try? FileManager.default.removeItem(at: clip) }
        let fixture = try await MobileSignedInFixture(itemsPerSection: 2, includesVideo: true)
        defer { fixture.removeCache() }
        let lifetime = VideoStreamLifetimeProbe()
        var backend = fixture.backend
        backend.streamingAssetLoader = { uid in
            lifetime.recordLoad(uid)
            return StreamingVideoAsset(asset: AVURLAsset(url: clip), retaining: lifetime)
        }
        let model = MobileLibraryModel()
        fixture.install(
            into: model, backend: backend, sections: fixture.sections, thumbnailFeed: fixture.feed,
            thumbnailCache: fixture.cache)
        let router = MobileViewerRouter()
        let arrangement = ArrangementFact()
        let hosted = HostedTestWindow(scene: try XCTUnwrap(UIApplication.shared.foregroundWindowScene))
        let root = UIHostingController(
            rootView: ArrangedViewer(router: router, model: model, arrangement: arrangement))
        hosted.window.rootViewController = root
        hosted.window.makeKeyAndVisible()
        defer {
            root.presentedViewController?.dismiss(animated: false)
            hosted.close()
        }
        let index = try XCTUnwrap(fixture.items.firstIndex(where: \.isVideo))
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            router.presentation = MobileViewerPresentation(
                index: index - 1, items: fixture.items, context: ViewerCollectionContext(filter: .all),
                showsInfoInitially: false)
        }
        func views<T>(_ type: T.Type) -> [T] {
            func find(_ view: UIView) -> [T] {
                [view as? T].compactMap(\.self) + view.subviews.flatMap(find)
            }
            return (root.presentedViewController?.view).map(find) ?? []
        }
        var photo: MobileZoomableImage.Coordinator? {
            views(UIScrollView.self).compactMap { $0.delegate as? MobileZoomableImage.Coordinator }.first
        }
        var controlsAreHidden: Bool? { views(UINavigationBar.self).first?.accessibilityElementsHidden }
        try await require("SETUP: the photo before the video shows with the controls") {
            photo != nil && controlsAreHidden == false
        }
        let shownPhoto = photo
        let pager = try XCTUnwrap(controllers(UIPageViewController.self, in: root.presentedViewController).first)
        let photoPage = try XCTUnwrap(pager.viewControllers?.first)
        let videoPage = try XCTUnwrap(pager.dataSource?.pageViewController(pager, viewControllerAfter: photoPage))
        // The pager names the next page when the finger lifts, and the viewer changes while that page still moves.
        pager.setViewControllers([videoPage], direction: .forward, animated: false)
        shownPhoto?.onSingleTap()
        try await require("SETUP: a tap hides the controls") { controlsAreHidden == true }
        XCTAssertTrue(pager.viewControllers?.first === videoPage, "A change of the viewer takes the swipe back")
        pager.delegate?.pageViewController?(
            pager, didFinishAnimating: true, previousViewControllers: [photoPage], transitionCompleted: true)
        try await require("The video page shows the controls again") { controlsAreHidden == false }
        try await require("SETUP: the video plays") {
            playerControllers(in: root.presentedViewController).first?.player?.timeControlStatus == .playing
        }
        let controller = try XCTUnwrap(playerControllers(in: root.presentedViewController).first)
        let player = try XCTUnwrap(controller.player)
        XCTAssertFalse(controller.showsPlaybackControls, "The viewer draws the controls")

        for divided in [true, false] {
            let before = player.currentTime().seconds
            arrangement.isDivided = divided
            try await require("The arrangement reaches the viewer and playback goes on") {
                arrangement.rendered == divided && player.timeControlStatus == .playing
                    && player.currentTime().seconds > before
            }
            let mounted = playerControllers(in: root.presentedViewController)
            XCTAssertEqual(mounted.count, 1)
            XCTAssertTrue(mounted.first === controller && controller.player === player)
            XCTAssertEqual(lifetime.loadedUIDs, [fixture.items[index].uid], "No arrangement loads another stream")
            XCTAssertEqual(lifetime.closeCount, 0)
        }
        withTransaction(transaction) { router.presentation = nil }
        try await require("Closing the viewer closes every stream that it opened") {
            lifetime.closeCount == lifetime.loadedUIDs.count
        }
        XCTAssertNil(player.currentItem)
    }
}

@MainActor private func playerControllers(in controller: UIViewController?) -> [AVPlayerViewController] {
    controllers(AVPlayerViewController.self, in: controller)
}

@MainActor private func controllers<T>(_ type: T.Type, in controller: UIViewController?) -> [T] {
    guard let controller else { return [] }
    if let match = controller as? T { return [match] }
    return controller.children.flatMap { controllers(type, in: $0) }
}

@MainActor private func require(_ message: String, condition: () -> Bool) async throws {
    let reached = try await pollUntil(every: .milliseconds(50), condition)
    XCTAssertTrue(reached, message)
}

@MainActor @Observable private final class ArrangementFact {
    var isDivided = false
    var rendered: Bool?
}

private struct ArrangedViewer: View {
    let router: MobileViewerRouter
    let model: MobileLibraryModel
    let arrangement: ArrangementFact

    var body: some View {
        Color.black.ignoresSafeArea()
            .fullScreenCover(item: Binding(get: { router.presentation }, set: { router.presentation = $0 })) {
                presentation in
                MobilePhotoViewer(
                    items: presentation.items, startIndex: presentation.index, context: presentation.context,
                    libraryModel: model, viewerRouter: router, showsInfoInitially: presentation.showsInfoInitially,
                    openPerson: { _ in XCTFail("Unexpected person navigation") }
                )
                .environment(\.mobileViewerIsDividedForTesting, arrangement.isDivided)
                .onChange(of: arrangement.isDivided, initial: true) { _, value in arrangement.rendered = value }
            }
    }
}

private final class VideoStreamLifetimeProbe: VideoStreamLifetime, @unchecked Sendable {
    private let lock = NSLock()
    private var loads: [PhotoUID] = []
    private var closes = 0
    var loadedUIDs: [PhotoUID] { lock.withLock { loads } }
    var closeCount: Int { lock.withLock { closes } }
    func recordLoad(_ uid: PhotoUID) { lock.withLock { loads.append(uid) } }
    func close() { lock.withLock { closes += 1 } }
}
