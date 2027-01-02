import AVFoundation
import AVKit
import Observation
import PhotoViewerCore
import PhotosCore
import PrivacyFeature
import SwiftUI
import UIKit
import XCTest

@testable import EncryptedMemoriesMobile
@testable import TimelineUIKitFeature

/// The photo information inspector of the production viewer: a trailing column beside the media in a regular
/// width window and a sheet in a compact width window, with the same viewer, pager and photo kept mounted while
/// the window resizes between the two (Split View, Slide Over, Stage Manager). This does not simulate a hinge.
///
/// The viewer is presented through the production route (`MobileViewerRouter` -> `.fullScreenCover(item:)`, as
/// `MobileMainTabView` does), not hosted directly as a window root. A directly hosted viewer takes a synthetic
/// resize path (window frame plus trait overrides, no presentation container) in which the native inspector split
/// collapses but leaves its 360 pt trailing content inset behind whenever the main thread is contended, for
/// example by the previous test's account teardown. The presented route resets the inset in every probe.
///
/// The cover is presented without animation. With the animated presentation, iPadOS 27 laid the split out during
/// the transition and never applied the inspector's content inset (photo under the column, pager 1032). This
/// fixture verifies the width adaptation, not the OS presentation transition; that initial-inset miss is recorded
/// as an open iPadOS 27 finding (Onyx: viewer-inspector-compact-viewport-regression).
final class MobileViewerInspectorTests: XCTestCase {
    /// A library model over `fixture` whose video streams the local clip.
    @MainActor private func installedModel(
        streaming clip: URL, from fixture: MobileSignedInFixture, lifetime: ViewerVideoLifetimeProbe? = nil
    ) -> MobileLibraryModel {
        var backend = fixture.backend
        backend.streamingAssetLoader = { uid in
            lifetime?.recordLoad(uid)
            let asset = AVURLAsset(url: clip)
            let owner = lifetime.map { $0 as AnyObject } ?? asset
            return StreamingVideoAsset(asset: asset, retaining: owner)
        }
        let model = MobileLibraryModel()
        fixture.install(
            into: model, backend: backend, sections: fixture.sections, thumbnailFeed: fixture.feed,
            thumbnailCache: fixture.cache)
        return model
    }

    /// Presents the fixture's video through the router without animation.
    @MainActor private func presentVideo(of fixture: MobileSignedInFixture, in router: MobileViewerRouter) throws {
        let videoIndex = try XCTUnwrap(fixture.items.firstIndex(where: \.isVideo))
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            router.presentation = MobileViewerPresentation(
                index: videoIndex, items: fixture.items, context: ViewerCollectionContext(filter: .all),
                showsInfoInitially: false)
        }
    }

    @MainActor func testVideoSurfaceStaysInsideHorizontalSafeArea() async throws {
        let clip = try await makeVideoClip()
        defer { try? FileManager.default.removeItem(at: clip) }
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let fixture = try await MobileSignedInFixture(itemsPerSection: 2, includesVideo: true)
        defer { fixture.removeCache() }
        let model = installedModel(streaming: clip, from: fixture)
        let router = MobileViewerRouter()
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        let root = UIHostingController(rootView: ViewerPresentationHost(router: router, libraryModel: model))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.presentedViewController?.dismiss(animated: false)
            hosted.close()
        }
        try presentVideo(of: fixture, in: router)
        try await Task.sleep(for: .seconds(2))
        _ = try await pollUntil { root.presentedViewController != nil }
        let viewer = try XCTUnwrap(root.presentedViewController, "SETUP: viewer presented")
        // A side inset before the injection is the vertical bar of iPhone Duo. The media extends under it (#2109).
        let hasTrailingBar = viewer.view.safeAreaInsets.right > 0
        viewer.additionalSafeAreaInsets.right = 80
        viewer.view.setNeedsLayout()
        viewer.view.layoutIfNeeded()
        try await Task.sleep(for: .seconds(1))
        _ = try await pollUntil {
            firstViewController(AVPlayerViewController.self, in: viewer)?.player?.currentItem?.status == .readyToPlay
        }
        let player = try XCTUnwrap(
            firstViewController(AVPlayerViewController.self, in: viewer), "SETUP: native video player must be mounted")
        XCTAssertEqual(player.player?.currentItem?.status, .readyToPlay, "SETUP: the local clip must be playable")
        let safe = viewer.view.safeAreaLayoutGuide.layoutFrame
        let frame = player.view.convert(player.view.bounds, to: viewer.view)
        XCTAssertGreaterThan(viewer.view.bounds.maxX - safe.maxX, 50, "SETUP: horizontal safe area is required")
        print("issue924 video frame=\(frame) safe=\(safe)")
        if hasTrailingBar {
            XCTAssertEqual(frame.maxX, viewer.view.bounds.maxX, accuracy: 1, "Video must extend under the vertical bar")
        } else {
            XCTAssertLessThanOrEqual(frame.maxX, safe.maxX + 1, "Video must remain inside the horizontal safe area")
        }
        XCTAssertGreaterThanOrEqual(frame.minX, safe.minX - 1)
    }

    /// The production route: the app lock conceals the root, and the viewer is a full-screen presentation below it
    /// whose pages live in their own hosting controllers. The cover flag must still reach the native video surface.
    @MainActor func testTheAppCoverPausesAndDetachesTheVideoInsideThePresentedViewer() async throws {
        let clip = try await makeVideoClip(frameCount: 60)
        defer { try? FileManager.default.removeItem(at: clip) }
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let fixture = try await MobileSignedInFixture(itemsPerSection: 2, includesVideo: true)
        defer { fixture.removeCache() }
        let model = installedModel(streaming: clip, from: fixture)
        let router = MobileViewerRouter()
        let cover = ViewerCoverState()
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        let root = UIHostingController(rootView: CoveredViewerHost(cover: cover, router: router, libraryModel: model))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.presentedViewController?.dismiss(animated: false)
            hosted.close()
        }
        try presentVideo(of: fixture, in: router)
        var surface: AVPlayerViewController?
        let mounted = try await pollUntil(every: .milliseconds(50)) {
            surface = firstViewController(AVPlayerViewController.self, in: root.presentedViewController)
            return surface?.player?.currentItem?.status == .readyToPlay
        }
        XCTAssertTrue(mounted, "SETUP: the presented viewer must mount the playable video")
        let controller = try XCTUnwrap(surface)
        let player = try XCTUnwrap(controller.player)
        player.play()
        let playing = try await pollUntil(every: .milliseconds(20)) { player.rate != 0 }
        XCTAssertTrue(playing, "SETUP: playback must start before the cover")

        cover.isCovered = true
        let concealed = try await pollUntil(every: .milliseconds(20)) {
            controller.player == nil && player.rate == 0
        }
        XCTAssertTrue(concealed, "The cover must pause the video and detach it from the presented viewer")
        cover.isCovered = false
        let returned = try await pollUntil(every: .milliseconds(20)) {
            controller.player === player
        }
        XCTAssertTrue(returned, "Uncovering must attach the same player again")
        XCTAssertEqual(player.rate, 0, "Uncovering alone must not resume playback")
    }

    @MainActor func testInterruptedPlaybackPreparesTheSameVideoWithoutPlayingIt() async throws {
        let runtime = LibraryRuntimeState.shared
        let previousNetwork = runtime.snapshot().network
        runtime.update { $0.network = .init() }
        defer { runtime.update { $0.network = previousNetwork } }
        let clip = try await makeVideoClip(frameCount: 60)
        defer { try? FileManager.default.removeItem(at: clip) }
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let fixture = try await MobileSignedInFixture(itemsPerSection: 2, includesVideo: true)
        defer { fixture.removeCache() }
        let video = try XCTUnwrap(fixture.items.first(where: \.isVideo))
        let lifetime = ViewerVideoLifetimeProbe()
        let model = installedModel(streaming: clip, from: fixture, lifetime: lifetime)
        let router = MobileViewerRouter()
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        let root = UIHostingController(rootView: ViewerPresentationHost(router: router, libraryModel: model))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.presentedViewController?.dismiss(animated: false)
            hosted.close()
        }
        try presentVideo(of: fixture, in: router)
        func player() -> AVPlayer? {
            firstViewController(AVPlayerViewController.self, in: root.presentedViewController)?.player
        }
        try await waitForVideo("The video is playing before the loss") {
            guard let video = player() else { return false }
            return video.timeControlStatus == .playing && video.currentTime().seconds > 0
        }
        let original = try XCTUnwrap(player())
        let item = try XCTUnwrap(original.currentItem)

        runtime.update { $0.network = .init(isReachable: false) }
        let interruption = NSError(
            domain: "AVFoundationErrorDomain", code: -11800,
            userInfo: [NSUnderlyingErrorKey: URLError(.networkConnectionLost)])
        NotificationCenter.default.post(
            name: .AVPlayerItemFailedToPlayToEndTime, object: item,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: interruption])
        try await waitForVideo("The failed player is detached while offline") { original.currentItem == nil }
        XCTAssertEqual(lifetime.loadedUIDs, [video.uid])

        runtime.update { $0.network = .init() }
        try await waitForVideo("A new player prepares the same video after the return") {
            guard let replacement = player() else { return false }
            return replacement !== original && replacement.currentItem?.status == .readyToPlay
        }
        let replacement = try XCTUnwrap(player())
        XCTAssertEqual(replacement.timeControlStatus, .paused, "Reconnection must not start playback")
        XCTAssertEqual(replacement.currentTime().seconds, 0, accuracy: 0.01)
        XCTAssertEqual(lifetime.loadedUIDs, [video.uid, video.uid])
        let pager = try XCTUnwrap(firstViewController(UIPageViewController.self, in: root.presentedViewController))
        let videoPage = try XCTUnwrap(pager.viewControllers?.first)
        let nextPage = pager.dataSource?.pageViewController(pager, viewControllerAfter: videoPage)
        let photoPage = try XCTUnwrap(
            nextPage ?? pager.dataSource?.pageViewController(pager, viewControllerBefore: videoPage))
        let direction: UIPageViewController.NavigationDirection = nextPage == nil ? .reverse : .forward
        func turn(
            to page: UIViewController, from previous: UIViewController,
            direction: UIPageViewController.NavigationDirection
        ) {
            pager.setViewControllers([page], direction: direction, animated: false)
            pager.delegate?.pageViewController?(
                pager, didFinishAnimating: true, previousViewControllers: [previous], transitionCompleted: true)
        }
        func pageAwayAndBack(from current: AVPlayer) async throws -> AVPlayer {
            turn(to: photoPage, from: videoPage, direction: direction)
            try await waitForVideo("The photo page detaches the video") { current.currentItem == nil }
            turn(to: videoPage, from: photoPage, direction: direction == .forward ? .reverse : .forward)
            try await waitForVideo("The video is ready after paging back") {
                firstViewController(AVPlayerViewController.self, in: videoPage)?.player?.currentItem?.status
                    == .readyToPlay
            }
            return try XCTUnwrap(firstViewController(AVPlayerViewController.self, in: videoPage)?.player)
        }

        let returned = try await pageAwayAndBack(from: replacement)
        XCTAssertEqual(returned.timeControlStatus, .paused, "Paging back cannot replace the first Play request")
        returned.play()
        try await waitForVideo("The prepared video can play on request") {
            returned.timeControlStatus == .playing && returned.currentTime().seconds > 0
        }
        let replayed = try await pageAwayAndBack(from: returned)
        XCTAssertNotEqual(replayed.timeControlStatus, .paused, "Paging back starts the video after Play was requested")
    }

    @MainActor func testPausedVideoKeepsPlayerStreamAndSeekTimeAcrossResizes() async throws {
        try await verifyVideoContinuity(playing: false)
    }

    @MainActor func testPlayingVideoKeepsPlayerStreamAndProgressAcrossResizes() async throws {
        try await verifyVideoContinuity(playing: true)
    }

    /// AVPlayer documents no time limit for calling a seek completion handler (#1406). The shared seek setup of the
    /// video tests must still end once the seek takes effect.
    @MainActor func testSeekSetupEndsWithoutTheSeekCompletionHandler() async throws {
        let clip = try await makeVideoClip(frameCount: 60)
        defer { try? FileManager.default.removeItem(at: clip) }
        let player = CompletionDroppingPlayer(playerItem: AVPlayerItem(url: clip))
        try await waitForVideo("SETUP: the local clip becomes ready") { player.currentItem?.status == .readyToPlay }
        let setup = SeekSetupProbe()
        Task { @MainActor in
            do {
                try await pauseAndSeek(player, to: 8)
            } catch {
                setup.error = error
            }
            setup.ended = true
        }
        // Longer than the setup's own bound, so a failing setup reports its own message first.
        let ended = try await pollUntil(timeout: hostedWaitLimit * 2, every: .milliseconds(50)) { setup.ended }
        XCTAssertTrue(ended, "The seek setup must end without a call of the seek completion handler")
        if let error = setup.error { throw error }
        XCTAssertEqual(player.timeControlStatus, .paused)
        XCTAssertEqual(player.currentTime().seconds, 8, accuracy: 0.1)
    }

    /// Window resizing is a hosted baseline, not a simulated fold or display handoff.
    @MainActor private func verifyVideoContinuity(playing: Bool) async throws {
        let clip = try await makeVideoClip(frameCount: 60)
        defer { try? FileManager.default.removeItem(at: clip) }
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let fixture = try await MobileSignedInFixture(itemsPerSection: 2, includesVideo: true)
        defer { fixture.removeCache() }
        let lifetime = ViewerVideoLifetimeProbe()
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
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        let originalBounds = scene.coordinateSpace.bounds
        window.frame = originalBounds
        let root = UIHostingController(rootView: ViewerPresentationHost(router: router, libraryModel: model))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.presentedViewController?.dismiss(animated: false)
            hosted.close()
        }
        let videoIndex = try XCTUnwrap(fixture.items.firstIndex(where: \.isVideo))
        let uid = fixture.items[videoIndex].uid
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            router.presentation = MobileViewerPresentation(
                index: videoIndex, items: fixture.items, context: ViewerCollectionContext(filter: .all),
                showsInfoInitially: false)
        }
        func findPlayers(_ controller: UIViewController) -> [AVPlayerViewController] {
            if let player = controller as? AVPlayerViewController { return [player] }
            return controller.children.flatMap(findPlayers)
        }
        try await waitForVideo("SETUP: production viewer mounts one ready player") {
            guard let viewer = root.presentedViewController else { return false }
            let controllers = findPlayers(viewer)
            return controllers.count == 1 && controllers[0].player?.currentItem?.status == .readyToPlay
        }
        let viewer = try XCTUnwrap(root.presentedViewController)
        let controller = try XCTUnwrap(findPlayers(viewer).first)
        let player = try XCTUnwrap(controller.player)
        let playerItem = try XCTUnwrap(player.currentItem)
        XCTAssertGreaterThan(playerItem.duration.seconds, 30, "SETUP: clip must outlast the resize sequence")
        try await pauseAndSeek(player, to: 8)
        if playing {
            player.play()
            try await waitForVideo("SETUP: video actually progresses before resizing") {
                player.timeControlStatus == .playing && player.currentTime().seconds > 8.2
            }
        }
        let sizes = [
            CGSize(width: 466, height: 678), CGSize(width: 951, height: 669), originalBounds.size,
        ]
        var report: [String] = []
        for (step, size) in sizes.enumerated() {
            let before = player.currentTime().seconds
            let traits: UIUserInterfaceSizeClass = size.width > 820 ? .regular : .compact
            window.traitOverrides.horizontalSizeClass = traits
            root.traitOverrides.horizontalSizeClass = traits
            viewer.traitOverrides.horizontalSizeClass = traits
            window.frame = CGRect(origin: .zero, size: size)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertEqual(window.bounds.size, size, "step \(step): the requested resize must occur")
            let mounted = findPlayers(viewer)
            XCTAssertEqual(mounted.count, 1, "step \(step): exactly one native controller stays mounted")
            XCTAssertTrue(mounted.first === controller, "step \(step): resize retains the native controller")
            XCTAssertTrue(controller.player === player, "step \(step): resize retains the player")
            XCTAssertTrue(player.currentItem === playerItem, "step \(step): resize retains the stream's item")
            XCTAssertEqual(lifetime.loadedUIDs, [uid], "step \(step): resize must not reload the stream")
            XCTAssertEqual(lifetime.closeCount, 0, "step \(step): resize must not close the live stream")
            XCTAssertEqual(router.presentation?.items[videoIndex].uid, uid)
            if playing {
                try await waitForVideo("step \(step): playback continues after resizing") {
                    player.timeControlStatus == .playing && player.currentTime().seconds > before + 0.2
                }
            } else {
                XCTAssertEqual(player.timeControlStatus, .paused, "step \(step): resize must not resume playback")
                XCTAssertEqual(player.currentTime().seconds, 8, accuracy: 0.1, "step \(step): seek time survives")
            }
            report.append("step=\(step) size=\(size) time=\(player.currentTime().seconds) playing=\(playing)")
        }
        withTransaction(transaction) { router.presentation = nil }
        try await waitForVideo("Closing the viewer releases its stream") { lifetime.closeCount == 1 }
        XCTAssertNil(player.currentItem, "Closing the viewer detaches the native item")
        XCTAssertEqual(lifetime.loadedUIDs, [uid])
        XCTAssertEqual(lifetime.closeCount, 1)
        let attachment = XCTAttachment(string: report.joined(separator: "\n"))
        attachment.name = playing ? "playing-video-resize" : "paused-video-resize"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor private func waitForVideo(_ message: String, condition: () -> Bool) async throws {
        let held = try await pollUntil(every: .milliseconds(50), condition)
        _ = try XCTUnwrap(held ? true : nil, message)
    }

    private func makeVideoClip(frameCount: Int = 3) async throws -> URL {
        let clip = try? await MobileFixturePlayableClip.make(seconds: frameCount)
        return try XCTUnwrap(clip, "SETUP: local video generation must succeed")
    }

    @MainActor func testInspectorAdaptsBetweenColumnAndSheetWhileTheViewerStaysMounted() async throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad, "column-to-sheet adaptation requires an iPad window")
        try await verifyViewer(inspector: true)
    }

    @MainActor func testViewerPreservesPhotoAndZoomAcrossPhoneRotation() async throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .phone, "this probe covers phone safe areas during rotation")
        try await verifyViewer(inspector: false)
    }

    @MainActor private func verifyViewer(inspector: Bool) async throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let fixture = try await MobileSignedInFixture(itemsPerSection: 6)
        defer { fixture.removeCache() }
        let model = MobileLibraryModel()
        fixture.install(into: model)
        let router = MobileViewerRouter()
        let fullBounds = scene.coordinateSpace.bounds
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        window.frame = fullBounds
        let root = UIHostingController(rootView: ViewerPresentationHost(router: router, libraryModel: model))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.presentedViewController?.dismiss(animated: false)
            hosted.close()
        }
        try await Task.sleep(for: .milliseconds(300))
        // Present without animation: see the type comment.
        var noAnimation = Transaction()
        noAnimation.disablesAnimations = true
        withTransaction(noAnimation) {
            router.presentation = MobileViewerPresentation(
                index: 2, items: fixture.items, context: ViewerCollectionContext(filter: .all),
                showsInfoInitially: inspector)
        }
        try await Task.sleep(for: .seconds(2))
        _ = try await pollUntil { root.presentedViewController != nil }
        let viewerHost = try XCTUnwrap(
            root.presentedViewController, "the router presents the production viewer as a full-screen cover")
        var report: [String] = []
        defer { writeArtifact("viewer-inspector-report.txt", Data(report.joined(separator: "\n").utf8)) }

        func pager() -> UIPageViewController? {
            var result: UIPageViewController?
            func walk(_ controller: UIViewController?) {
                guard let controller, result == nil else { return }
                if let pageController = controller as? UIPageViewController { result = pageController }
                controller.children.forEach(walk)
            }
            walk(viewerHost)
            return result
        }
        /// The zoomable media viewport of the current page: the UIScrollView of MobileZoomableImage, identified by
        /// its zoomable bounds (a plain UIScrollView defaults to equal minimum and maximum zoom scales).
        func zoomableViewport() throws -> UIScrollView {
            let pageController = try XCTUnwrap(pager(), "the production viewer hosts its UIPageViewController")
            let page = try XCTUnwrap(pageController.viewControllers?.first, "the pager hosts the current media page")
            var result: UIScrollView?
            func walk(_ view: UIView) {
                guard result == nil else { return }
                if let scrollView = view as? UIScrollView, scrollView.maximumZoomScale > scrollView.minimumZoomScale {
                    result = scrollView
                    return
                }
                view.subviews.forEach(walk)
            }
            walk(page.view)
            return try XCTUnwrap(result, "the media page hosts the zoomable UIScrollView of MobileZoomableImage")
        }
        func layout(_ label: String) throws -> (viewportWidth: CGFloat, presented: Bool) {
            let pagerWidth = try XCTUnwrap(pager(), "the production viewer hosts its UIPageViewController").view.bounds
                .width
            let viewport = try zoomableViewport()
            let presented = viewerHost.presentedViewController != nil
            report.append(
                "\(label): window=\(Int(window.bounds.width)) controllerSizeClass=\(viewerHost.traitCollection.horizontalSizeClass.rawValue) pager=\(Int(pagerWidth)) viewport=\(Int(viewport.bounds.width)) presentedSheet=\(presented)"
            )
            return (viewport.bounds.width, presented)
        }
        let initialPager = try XCTUnwrap(pager(), "the production viewer hosts its UIPageViewController")
        let initialViewport = try zoomableViewport()
        let isRegular = window.traitCollection.horizontalSizeClass == .regular
        let initialSizeClass = window.traitCollection.horizontalSizeClass
        report.append("initial sizeClass regular=\(isRegular)")

        // Native chrome: the viewer's own navigation bar is mounted inside the cover, and the media surface keeps
        // the touch centre (the Live Photo press and the chrome tap land on the zoomable page, not on a bar).
        func viewerDescendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(viewerDescendants) }
        func verifyEdgeEffects(_ stage: String) throws {
            let strip = try XCTUnwrap(
                viewerDescendants(viewerHost.view).compactMap { $0 as? MobileViewerFilmstripCollectionView }.first,
                "The viewer must contain the route filmstrip")
            let pagerScroll = try XCTUnwrap(
                try XCTUnwrap(pager()).view.subviews.compactMap { $0 as? UIScrollView }.first,
                "The viewer must contain its native paging scroll view")
            for (name, scroll) in [
                ("filmstrip", strip as UIScrollView), ("pager", pagerScroll), ("photo", try zoomableViewport()),
            ] {
                XCTAssertTrue(scroll.leftEdgeEffect.isHidden, "\(stage): \(name) must hide its left edge effect")
                XCTAssertTrue(scroll.rightEdgeEffect.isHidden, "\(stage): \(name) must hide its right edge effect")
            }
        }
        try verifyEdgeEffects("initial")
        let viewerBars = viewerDescendants(viewerHost.view).filter { $0 is UINavigationBar }
        XCTAssertFalse(viewerBars.isEmpty, "the production viewer must mount a native navigation bar")
        let mediaCenter = initialViewport.convert(
            CGPoint(x: initialViewport.bounds.midX, y: initialViewport.bounds.midY), to: viewerHost.view)
        let centerHit = viewerHost.view.hitTest(mediaCenter, with: nil)
        XCTAssertTrue(
            centerHit.map { $0 === initialViewport || $0.isDescendant(of: initialViewport) } ?? false,
            "the media centre must hit-test to the zoomable page, not to chrome")
        let centerHitType = centerHit.map { String(describing: type(of: $0)) } ?? "nil"
        report.append("native chrome: navigationBars=\(viewerBars.count) centerHit=\(centerHitType)")

        func resize(_ bounds: CGRect, sizeClass: UIUserInterfaceSizeClass) {
            window.traitOverrides.horizontalSizeClass = sizeClass
            root.traitOverrides.horizontalSizeClass = sizeClass
            viewerHost.traitOverrides.horizontalSizeClass = sizeClass
            window.frame = bounds
            window.layoutIfNeeded()
        }

        // Regular width (iPad full window): the inspector is a trailing column, nothing is presented modally, and
        // the pager and its media viewport shrink beside the inspector. Compact width (iPhone, narrow iPad
        // window): the same information is a sheet over the
        // full-width media viewport.
        if inspector {
            let initial = try layout("initial")
            if isRegular {
                XCTAssertFalse(initial.presented, "regular width shows the inspector as a column, not a sheet")
                XCTAssertGreaterThanOrEqual(
                    window.bounds.width - initial.viewportWidth, 250,
                    "the media viewport leaves room for the inspector column")
            } else {
                XCTAssertTrue(initial.presented, "compact width shows the inspector as a sheet")
                XCTAssertEqual(
                    initial.viewportWidth, window.bounds.width, accuracy: 1,
                    "the media viewport fills the compact window")
            }
            snapshot(window, "viewer-inspector-\(isRegular ? "regular" : "compact")-initial")

            // Resize to a compact width and back; the viewer and its pager stay the same instances.
            let compactWidth = min(fullBounds.width, 420)
            // Changing a test UIWindow's frame does not change its scene's size-class traits.
            // Supply both inputs that a real compact iPad window receives from the system.
            let compactBounds = CGRect(x: 0, y: 0, width: compactWidth, height: fullBounds.height)
            resize(compactBounds, sizeClass: .compact)
            try await Task.sleep(for: .milliseconds(1500))
            let compact = try layout("compact")
            XCTAssertTrue(pager() === initialPager, "resizing must not remount the viewer pager")
            XCTAssertTrue(try zoomableViewport() === initialViewport, "resizing must not remount the current photo")
            // Native inspector adaptation differs by OS. It may hide the column on entering compact width.
            // If no sheet covers the photo, the photo must already fill the available width.
            if compact.presented {
                XCTAssertGreaterThan(compact.viewportWidth, 0)
            } else {
                XCTAssertEqual(compact.viewportWidth, compactWidth, accuracy: 1)
            }
            snapshot(window, "viewer-inspector-compact-after-resize")

            resize(fullBounds, sizeClass: initialSizeClass)
            try await Task.sleep(for: .milliseconds(1500))
            let restored = try layout("restored")
            XCTAssertTrue(pager() === initialPager, "resizing back must not remount the viewer pager")
            XCTAssertTrue(
                try zoomableViewport() === initialViewport, "resizing back must not remount the current photo")
            if isRegular {
                XCTAssertFalse(restored.presented, "regular width returns to the inspector column")
                XCTAssertGreaterThanOrEqual(window.bounds.width - restored.viewportWidth, 250)
            } else {
                XCTAssertTrue(restored.presented)
            }
            snapshot(window, "viewer-inspector-\(isRegular ? "regular" : "compact")-restored")

            resize(compactBounds, sizeClass: .compact)
            try await Task.sleep(for: .milliseconds(1500))
            if let sheet = viewerHost.presentedViewController {
                let bars = descendants(sheet.presentationController?.containerView ?? window).compactMap {
                    $0 as? UINavigationBar
                }
                let navigationItems = bars.flatMap { $0.items ?? [] }
                var toolbarItems: [UIBarButtonItem] = []
                for item in navigationItems {
                    toolbarItems.append(contentsOf: item.leftBarButtonItems ?? [])
                    toolbarItems.append(contentsOf: item.rightBarButtonItems ?? [])
                    for groups in [item.leadingItemGroups, item.centerItemGroups, item.trailingItemGroups] {
                        for group in groups { toolbarItems.append(contentsOf: group.barButtonItems) }
                    }
                }
                // This inspector's root toolbar has exactly one action: Close. SwiftUI does not expose its accessibility
                // label on the UIKit item in a hosted test. Require the unique action instead of guessing a private view.
                XCTAssertEqual(toolbarItems.count, 1, "the inspector root toolbar contains only its Close action")
                let closeItem = try XCTUnwrap(toolbarItems.first)
                let closeAction = try XCTUnwrap(closeItem.action)
                XCTAssertTrue(
                    UIApplication.shared.sendAction(closeAction, to: closeItem.target, from: closeItem, for: nil))
                try await Task.sleep(for: .milliseconds(1500))
            }
            let dismissed = try layout("compact-dismissed")
            XCTAssertFalse(dismissed.presented, "Close dismisses only the inspector")
            XCTAssertTrue(pager() === initialPager)
            XCTAssertTrue(try zoomableViewport() === initialViewport)
            XCTAssertEqual(dismissed.viewportWidth, compactWidth, accuracy: 1, "visible media fills the compact window")
            snapshot(window, "viewer-inspector-compact-dismissed")
        }

        if UIDevice.current.userInterfaceIdiom == .phone {
            let originalOrientation = scene.interfaceOrientation
            // iPhone Duo keeps a vertical bar at one side, and the photo extends under it (#2109).
            let hasVerticalBar = window.safeAreaInsets.left > 0 || window.safeAreaInsets.right > 0
            func rotate(to orientation: UIInterfaceOrientation) async throws {
                let mask: UIInterfaceOrientationMask =
                    switch orientation {
                    case .landscapeLeft: .landscapeLeft
                    case .landscapeRight: .landscapeRight
                    case .portraitUpsideDown: .portraitUpsideDown
                    default: .portrait
                    }
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
                    XCTFail("viewer rotation failed: \(error.localizedDescription)")
                }
                _ = try await pollUntil(every: .milliseconds(100)) { scene.interfaceOrientation == orientation }
                XCTAssertEqual(scene.interfaceOrientation, orientation)
                window.frame = scene.coordinateSpace.bounds
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(750))
            }
            initialViewport.setZoomScale(2, animated: false)
            let zoom = initialViewport.zoomScale
            do {
                try await rotate(to: originalOrientation.isLandscape ? .portrait : .landscapeRight)
                XCTAssertTrue(pager() === initialPager)
                XCTAssertTrue(try zoomableViewport() === initialViewport)
                XCTAssertEqual(initialViewport.zoomScale, zoom, accuracy: 0.01, "rotation preserves the photo zoom")
                try verifyEdgeEffects("rotated")
                let usable = hasVerticalBar ? window.bounds : window.safeAreaLayoutGuide.layoutFrame
                let media = initialViewport.convert(initialViewport.bounds, to: window)
                XCTAssertEqual(
                    media.width, usable.width, accuracy: 1, "the photo uses the width between device safe areas")
                XCTAssertEqual(
                    media.midX, usable.midX, accuracy: 1, "the photo remains centered between device safe areas")
                report.append("rotated: media=\(media) usable=\(usable) zoom=\(initialViewport.zoomScale)")
                snapshot(window, "viewer-rotated-with-zoom")
            } catch {
                try? await rotate(to: originalOrientation)
                throw error
            }
            try await rotate(to: originalOrientation)
            XCTAssertEqual(initialViewport.zoomScale, zoom, accuracy: 0.01)
        }

        let previousPage = try XCTUnwrap(initialPager.viewControllers?.first)
        let nextPage = try XCTUnwrap(
            initialPager.dataSource?.pageViewController(initialPager, viewControllerAfter: previousPage))
        initialPager.setViewControllers([nextPage], direction: .forward, animated: false)
        initialPager.delegate?.pageViewController?(
            initialPager, didFinishAnimating: true, previousViewControllers: [previousPage], transitionCompleted: true)
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertTrue(initialPager.viewControllers?.first === nextPage, "paging must show the next photo")
        XCTAssertFalse(try zoomableViewport() === initialViewport, "paging must mount the next photo viewport")
        try verifyEdgeEffects("after paging")

        let text = report.joined(separator: "\n")
        let attachment = XCTAttachment(string: text)
        attachment.name = "viewer-inspector-report"
        attachment.lifetime = .keepAlways
        add(attachment)
        writeArtifact("viewer-inspector-report.txt", Data(text.utf8))
    }
}

/// A player whose seek with a completion handler moves the playhead but never calls the handler.
private final class CompletionDroppingPlayer: AVPlayer {
    override func seek(
        to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
        completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        super.seek(to: time, toleranceBefore: toleranceBefore, toleranceAfter: toleranceAfter)
    }
}

@MainActor private final class SeekSetupProbe {
    var ended = false
    var error: (any Error)?
}

private final class ViewerVideoLifetimeProbe: VideoStreamLifetime, @unchecked Sendable {
    private let lock = NSLock()
    private var loads: [PhotoUID] = []
    private var closes = 0

    var loadedUIDs: [PhotoUID] { lock.withLock { loads } }
    var closeCount: Int { lock.withLock { closes } }

    func recordLoad(_ uid: PhotoUID) { lock.withLock { loads.append(uid) } }
    func close() { lock.withLock { closes += 1 } }
}

@MainActor @Observable
private final class ViewerCoverState {
    var isCovered = false
}

/// The app root conceals its content the way `MobileSupportedAppRoot` does, above the viewer's presentation.
private struct CoveredViewerHost: View {
    let cover: ViewerCoverState
    let router: MobileViewerRouter
    let libraryModel: MobileLibraryModel

    var body: some View {
        ViewerPresentationHost(router: router, libraryModel: libraryModel)
            .protectedContent(isCovered: cover.isCovered)
    }
}

/// The production viewer presentation: one `.fullScreenCover(item:)` bound to the viewer router, the way
/// `MobileMainTabView` presents `MobilePhotoViewer` (see `EncryptedMemoriesMobileApp.swift`).
private struct ViewerPresentationHost: View {
    let router: MobileViewerRouter
    let libraryModel: MobileLibraryModel

    var body: some View {
        Color.black
            .ignoresSafeArea()
            .fullScreenCover(
                item: Binding(
                    get: { router.presentation },
                    set: { router.presentation = $0 }
                )
            ) { presentation in
                MobilePhotoViewer(
                    items: presentation.items,
                    startIndex: presentation.index,
                    context: presentation.context,
                    libraryModel: libraryModel,
                    viewerRouter: router,
                    showsInfoInitially: presentation.showsInfoInitially,
                    openPerson: { _ in XCTFail("Unexpected person navigation") }
                )
            }
    }
}
