import AppKit
import GridCore
import MetalGridComposeCore
import MetalGridTextureCore
import MetalKit
import PhotosCore
import Testing
import TimelineCore

@testable import TimelineFeature

@MainActor
@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct MetalGridWindowVisibilityTests {
    @Test func switchingWindowAppearanceUpdatesTheGridSurface() throws {
        let fixture = try Fixture()
        defer { fixture.detach() }
        let drawable = try #require(fixture.host.subviews.compactMap { $0 as? MTKView }.first)

        fixture.window.appearance = NSAppearance(named: .darkAqua)
        #expect(abs(drawable.clearColor.red - 0.122) < 0.001)

        fixture.window.appearance = NSAppearance(named: .aqua)
        #expect(drawable.clearColor.red == 1)
    }

    @Test func systemColorChangeRefreshesTheGridAccentWithoutChangingAppearance() throws {
        let fixture = try Fixture()
        defer { fixture.detach() }
        fixture.window.appearance = NSAppearance(named: .aqua)
        let coordinator = fixture.host.coordinator
        let currentAccent = coordinator.gridAccent.vector
        let staleAccent = MetalGridAccent(MetalGridGlyphColor(red: 0, green: 0, blue: 0, alpha: 0))
        coordinator.updateAppearance(clearColor: .init(), dark: false, highContrast: false, accent: staleAccent)
        var redrawRequested = false
        coordinator.onRequestRedraw = { redrawRequested = true }

        NotificationCenter.default.post(name: NSColor.systemColorsDidChangeNotification, object: nil)

        #expect(coordinator.gridAccent.vector == currentAccent)
        #expect(redrawRequested)
    }

    @Test func becomingVisibleRequestsFrameWithoutScrolling() throws {
        let fixture = try Fixture(count: 500)
        defer { fixture.detach() }
        fixture.host.layoutSubtreeIfNeeded()
        let grid = fixture.host.coordinator
        let origin = grid.clipView?.bounds.origin
        let id = try #require(fixture.source.flatUIDs.first)
        let offscreen = try #require(fixture.source.flatUIDs.last)
        fixture.window.testOcclusionState = [.visible]
        fixture.notifyVisibility()
        loadThumbnail(id, into: grid, source: fixture.source)

        for _ in 0..<3 {
            loadThumbnail(id, into: grid, source: fixture.source, overscan: [offscreen])
            try #require(grid.cache.isResident(offscreen))
            fixture.window.testOcclusionState = []
            fixture.notifyVisibility()
            #expect(!fixture.host.framePump.shouldTick)
            #expect(!grid.cache.isResident(offscreen), "A hidden window releases preloaded tiles before a warning")
            grid.cache.setResidencyPressureScale(0)

            fixture.window.testOcclusionState = [.visible]
            fixture.notifyVisibility()
            #expect(fixture.host.framePump.shouldTick)
            #expect(grid.clipView?.bounds.origin == origin)
            loadThumbnail(id, into: grid, source: fixture.source, now: 1)
            let frame = MetalGridFrameComposer.buildGroups(
                slots: [GridRenderSlot(index: 0, column: 0, row: 0, rect: CGRect(x: 0, y: 0, width: 64, height: 64))],
                flatUIDs: [id], cache: grid.cache, displayMode: .squareFillCrop, cornerRadius: 0,
                decorations: nil, now: 1)
            let quads = frame.groups.flatMap(\.quads)
            #expect(grid.cache.uploadsThisFrame == 0)
            #expect(quads.map(\.mode) == [.textured])
            #expect(quads.last?.alpha == 1)
            grid.cache.setResidencyPressureScale(1)
        }
        try #require(grid.beginZoom(holding: CGPoint(x: 400, y: 300), trigger: .pinch))
        grid.cache.setResidencyPressureScale(0)
        grid.scrubZoom(toLevel: 2.5)
        fixture.host.step()
        #expect(grid.cache.residentCount > 1, "the visible zoom tiles still load")
        #expect(fixture.source.prefetchedRequests.isEmpty, "the rest of the zoom pair waits under pressure")
        // Give the next zoom pair real work even when its photos all appeared in the previous frame.
        grid.cache.beginFrame(pinned: [], visibleIDs: [])
        grid.cache.evictToBudget(visibleOnly: true)
        grid.cache.setResidencyPressureScale(1)
        grid.scrubZoom(toLevel: 0.5)
        fixture.host.step()
        #expect(!fixture.source.prefetchedRequests.isEmpty, "the next pair can warm again")
        fixture.window.testOcclusionState = []
        fixture.notifyVisibility()
        #expect(!grid.isZoomActive)
    }

    @Test func aDenseZoomWarmsOnlyMissingTexturesAtGridSize() throws {
        let fixture = try Fixture(count: 500)
        defer { fixture.detach() }
        fixture.window.testOcclusionState = [.visible]
        fixture.notifyVisibility()
        fixture.host.layoutSubtreeIfNeeded()
        let grid = fixture.host.coordinator
        grid.level = 0
        let denseLevel = Double(grid.levelCount - 1)
        let anchor = CGPoint(x: 400, y: 300)
        try #require(grid.beginZoom(holding: anchor, trigger: .pinch))
        grid.scrubZoom(toLevel: denseLevel - 0.1)
        fixture.host.step()
        let first = fixture.source.prefetchedRequests
        #expect(!first.isEmpty)
        #expect(first.allSatisfy { $0.pixelSize > 0 && $0.pixelSize < 320 })
        #expect(first.contains { grid.cache.isResident($0.uid) }, "visible photos are uploaded during the first frame")

        grid.scrubZoom(toLevel: denseLevel - 1.5)
        fixture.host.step()
        let resident = Set(fixture.source.flatUIDs.filter { grid.cache.isResident($0) })
        let before = fixture.source.prefetchedRequests.count
        grid.scrubZoom(toLevel: denseLevel - 0.1)
        fixture.host.step()
        let next = fixture.source.prefetchedRequests.dropFirst(before)
        #expect(next.allSatisfy { !resident.contains($0.uid) })
    }

    @Test func unrelatedAndDetachedWindowsDoNotRequestFrames() throws {
        let fixture = try Fixture()
        defer { fixture.detach() }
        let other = VisibilityWindow()
        other.testOcclusionState = [.visible]
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: other)
        #expect(!fixture.host.framePump.shouldTick)

        fixture.detach()
        fixture.window.testOcclusionState = [.visible]
        fixture.notifyVisibility()
        #expect(!fixture.host.framePump.shouldTick)
    }

    @Test func movingToAnotherWindowRewiresVisibilityObserver() throws {
        let fixture = try Fixture()
        let nextWindow = VisibilityWindow()
        defer {
            fixture.detach()
            nextWindow.contentView = nil
        }
        fixture.detach()
        nextWindow.contentView = fixture.host
        fixture.window.testOcclusionState = [.visible]
        fixture.notifyVisibility()
        #expect(!fixture.host.framePump.shouldTick)

        nextWindow.testOcclusionState = [.visible]
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: nextWindow)
        #expect(fixture.host.framePump.shouldTick)
    }

    @Test func coldStartWithoutDrawableRetainsFrameAndDoesNotReportReady() throws {
        let fixture = try Fixture()
        defer { fixture.detach() }
        let view = UnavailableDrawableView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 600),
            device: try #require(MTLCreateSystemDefaultDevice()))
        var reportedReady = false
        fixture.host.coordinator.onContentReady = { reportedReady = true }
        var pump = GridFramePump()

        for _ in 0..<3 {
            let beganTick = pump.beginTick()
            #expect(beganTick)
            fixture.host.coordinator.draw(in: view)
            #expect(fixture.host.coordinator.lastRenderOutcome == .noDrawable)
            let keepsTicking = pump.completeTick(fixture.host.coordinator.lastRenderOutcome)
            #expect(keepsTicking)
            #expect(!reportedReady)
            #expect(fixture.source.imageReads == 0)
        }
    }

    @Test func missingVisiblePhotoAnimatesUntilReduceMotionIsEnabled() throws {
        let fixture = try Fixture()
        defer { fixture.detach() }
        let coordinator = fixture.host.coordinator
        let id = try #require(fixture.source.flatUIDs.first)
        var redraws = 0
        coordinator.onRequestRedraw = { redraws += 1 }
        coordinator.setPlaceholderReduceMotion(false)
        coordinator.updatePlaceholderPulse(visibleUIDs: [id], now: 1)
        #expect(coordinator.hasActiveAnimation(in: [id], now: 1))
        coordinator.setPlaceholderReduceMotion(true)
        coordinator.updatePlaceholderPulse(visibleUIDs: [id], now: 1.1)
        #expect(!coordinator.hasActiveAnimation(in: [id], now: 1.1))
        coordinator.setPlaceholderReduceMotion(false)
        coordinator.updatePlaceholderPulse(visibleUIDs: [id], now: 6)
        #expect(!coordinator.hasActiveAnimation(in: [id], now: 6))
        coordinator.setDataSource(fixture.source)
        coordinator.updatePlaceholderPulse(visibleUIDs: [id], now: 7)
        #expect(!coordinator.hasActiveAnimation(in: [id], now: 7))
        #expect(redraws > 0)
    }

    @Test func aTileWhoseThumbnailFailedStaysStaticAndLetsTheDisplayLinkIdle() throws {
        let fixture = try Fixture()
        defer { fixture.detach() }
        let coordinator = fixture.host.coordinator
        let id = try #require(fixture.source.flatUIDs.first)
        fixture.source.retryable = false
        coordinator.setPlaceholderReduceMotion(false)
        coordinator.updatePlaceholderPulse(visibleUIDs: [id], now: 1)
        let animating = coordinator.hasActiveAnimation(in: [id], now: 1)
        #expect(!animating)
        var pump = GridFramePump()
        let began = pump.beginTick()
        let keepsTicking = pump.completeTick(.drawn(hasPendingWork: animating))
        #expect(began)
        #expect(!keepsTicking)
        fixture.source.retryable = true
        coordinator.updatePlaceholderPulse(visibleUIDs: [id], now: 2)
        #expect(coordinator.hasActiveAnimation(in: [id], now: 2))
    }

    @Test func everyTileSharesOneSweepThatEndsForAllOfThemTogether() throws {
        let fixture = try Fixture(count: 2)
        defer { fixture.detach() }
        let coordinator = fixture.host.coordinator
        let ids = fixture.source.flatUIDs
        coordinator.setPlaceholderReduceMotion(false)
        coordinator.updatePlaceholderPulse(visibleUIDs: [ids[0]], now: 1)
        coordinator.updatePlaceholderPulse(visibleUIDs: ids, now: 3)
        #expect(coordinator.hasActiveAnimation(in: ids, now: 3))
        coordinator.updatePlaceholderPulse(visibleUIDs: ids, now: 5.9)
        #expect(!coordinator.hasActiveAnimation(in: ids, now: 5.9))
    }

    @Test func nativeScrollNotificationsRestartOnlyForNewLoadingTiles() throws {
        let fixture = try Fixture(count: 180)
        defer { fixture.detach() }
        fixture.window.testOcclusionState = [.visible]
        fixture.notifyVisibility()
        fixture.host.layoutSubtreeIfNeeded()
        let coordinator = fixture.host.coordinator
        let clip = try #require(coordinator.clipView)
        let scrollView = try #require(clip.enclosingScrollView)
        let document = try #require(clip.documentView)
        let travel = document.bounds.height - clip.bounds.height
        try #require(travel > 0, "SETUP: the grid must have scrollable photos")
        func visible() -> [PhotoUID] {
            coordinator.visibleCells().map { fixture.source.flatUIDs[$0.flatIndex] }
        }
        func update(_ time: Double) {
            coordinator.updatePlaceholderPulse(visibleUIDs: visible(), now: time)
        }
        clip.scroll(to: .zero)
        let initial = Set(visible())
        try #require(!initial.isEmpty)
        coordinator.setPlaceholderReduceMotion(false)
        update(0)
        update(5)
        #expect(!coordinator.hasActiveAnimation(in: visible(), now: 5))
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        clip.scroll(to: CGPoint(x: 0, y: travel / 3))
        try #require(!Set(visible()).subtracting(initial).isEmpty)
        update(10)
        #expect(!coordinator.hasActiveAnimation(in: visible(), now: 10), "A moving scroll does not restart the sweep")
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        update(10)
        #expect(coordinator.hasActiveAnimation(in: visible(), now: 10), "Native scroll-end starts one new sweep")
        update(15)
        #expect(!coordinator.hasActiveAnimation(in: visible(), now: 15))
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        update(16)
        #expect(!coordinator.hasActiveAnimation(in: visible(), now: 16))
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        update(17)
        #expect(!coordinator.hasActiveAnimation(in: visible(), now: 17), "The same tiles stay static")
        coordinator.setPlaceholderReduceMotion(true)
        let previous = Set(visible())
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        clip.scroll(to: CGPoint(x: 0, y: 2 * travel / 3))
        try #require(!Set(visible()).subtracting(previous).isEmpty)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        update(18)
        #expect(!coordinator.hasActiveAnimation(in: visible(), now: 18), "Reduce Motion stays static")
        coordinator.setPlaceholderReduceMotion(false)
        let beforeJump = Set(visible())
        fixture.host.scrollToBottom()
        try #require(!Set(visible()).subtracting(beforeJump).isEmpty)
        update(19)
        #expect(coordinator.hasActiveAnimation(in: visible(), now: 19), "An explicit jump starts one bounded sweep")
        update(24)
        #expect(!coordinator.hasActiveAnimation(in: visible(), now: 24))
    }

    @Test func newlyVisibleFailedTilesDoNotRestartTheOlderLoadingTiles() throws {
        let fixture = try Fixture(count: 180)
        defer { fixture.detach() }
        fixture.window.testOcclusionState = [.visible]
        fixture.notifyVisibility()
        fixture.host.layoutSubtreeIfNeeded()
        let coordinator = fixture.host.coordinator
        let clip = try #require(coordinator.clipView)
        let scrollView = try #require(clip.enclosingScrollView)
        func visible() -> [PhotoUID] {
            coordinator.visibleCells().map { fixture.source.flatUIDs[$0.flatIndex] }
        }
        clip.scroll(to: .zero)
        let initial = Set(visible())
        try #require(!initial.isEmpty)
        coordinator.setPlaceholderReduceMotion(false)
        coordinator.updatePlaceholderPulse(visibleUIDs: visible(), now: 0)
        coordinator.updatePlaceholderPulse(visibleUIDs: visible(), now: 5)
        #expect(!coordinator.hasActiveAnimation(in: visible(), now: 5))
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        clip.scroll(to: CGPoint(x: 0, y: 200))
        let final = Set(visible())
        let new = final.subtracting(initial)
        try #require(!new.isEmpty)
        try #require(!final.intersection(initial).isEmpty, "SETUP: an older loading tile remains visible")
        fixture.source.unavailableUIDs = new
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        coordinator.updatePlaceholderPulse(visibleUIDs: visible(), now: 10)
        #expect(!coordinator.hasActiveAnimation(in: visible(), now: 10), "Failed new tiles cannot restart older tiles")
    }

    @Test func theSweepRestartsWhenTheWindowBecomesVisibleAgain() throws {
        let fixture = try Fixture()
        defer { fixture.detach() }
        let coordinator = fixture.host.coordinator
        let id = try #require(fixture.source.flatUIDs.first)
        coordinator.setPlaceholderReduceMotion(false)
        fixture.window.testOcclusionState = [.visible]
        fixture.notifyVisibility()
        coordinator.updatePlaceholderPulse(visibleUIDs: [id], now: 1)
        #expect(coordinator.hasActiveAnimation(in: [id], now: 1))
        fixture.window.testOcclusionState = []
        fixture.notifyVisibility()
        fixture.window.testOcclusionState = [.visible]
        fixture.notifyVisibility()
        coordinator.updatePlaceholderPulse(visibleUIDs: [id], now: 100)
        #expect(coordinator.hasActiveAnimation(in: [id], now: 100))
        coordinator.updatePlaceholderPulse(visibleUIDs: [id], now: 105)
        #expect(!coordinator.hasActiveAnimation(in: [id], now: 105))
    }

    /// Uploads the tile's thumbnail through the coordinator's own texture cache, as a streamed frame does.
    private func loadThumbnail(
        _ id: PhotoUID, into coordinator: MetalGridCoordinator, source: ReadyGridDataSource,
        overscan: [PhotoUID] = [], now: Double = 0
    ) {
        _ = MetalGridFrameComposer.stream(
            cache: coordinator.cache, visibleIDs: [id], overscanIDs: overscan, effectiveUploadPixels: 64,
            allowUpgrade: false, now: now, hasImage: { _ in true }, canRetry: { _ in true },
            provideImage: { source.image(for: $0) })
    }

    @Test func replacingReadinessProxyRevokesOldAndRearmsNew() throws {
        let fixture = try Fixture()
        defer { fixture.detach() }
        let coordinator = fixture.host.coordinator
        let id = try #require(fixture.source.flatUIDs.first)
        loadThumbnail(id, into: coordinator, source: fixture.source)
        let old = GridProxy<PhotoUID>()
        let replacement = GridProxy<PhotoUID>()
        coordinator.connectReadinessProxy(old, revision: 4)
        coordinator.didRenderVisible([id])
        coordinator.connectReadinessProxy(replacement, revision: 7)
        var oldValues: [UInt64] = []
        var newValues: [UInt64] = []
        old.onContentReady = { oldValues.append($0) }
        replacement.onContentReady = { newValues.append($0) }
        #expect(oldValues.isEmpty)
        coordinator.didRenderVisible([id])
        #expect(newValues == [7])
        coordinator.connectReadinessProxy(nil, revision: 7)
        coordinator.setDataSource(fixture.source)
        #expect(oldValues.isEmpty)
    }

    @Test func pendingReadinessIsRevokedBySourceEpochAndDetachment() throws {
        for event in 0..<3 {
            let fixture = try Fixture()
            let coordinator = fixture.host.coordinator
            let id = try #require(fixture.source.flatUIDs.first)
            loadThumbnail(id, into: coordinator, source: fixture.source)
            let proxy = GridProxy<PhotoUID>()
            coordinator.onContentReady = { proxy.reportContentReady(revision: 4) }
            coordinator.onContentInvalidated = { proxy.invalidatePendingContentReady() }
            coordinator.didRenderVisible([id])
            switch event {
            case 0: coordinator.setDataSource(fixture.source)
            case 1: coordinator.setUploadBadges(PendingUploadBadges(contentEpochs: [id: 1]))
            default: fixture.detach()
            }
            var revisions: [UInt64] = []
            proxy.onContentReady = { revisions.append($0) }
            #expect(revisions.isEmpty)
            if event != 2 {
                coordinator.didRenderVisible([id])
                #expect(revisions == [4])
                fixture.detach()
            }
        }
    }

    @Test func provisionalKnownPlaceholdersReportReadyWithoutChangingOrdinaryReadiness() throws {
        let fixture = try Fixture(count: 2)
        defer { fixture.detach() }
        let coordinator = fixture.host.coordinator
        let ids = fixture.source.flatUIDs
        var readyCount = 0
        coordinator.onContentReady = { readyCount += 1 }
        coordinator.allowsPlaceholderContentReady = true
        coordinator.didRenderVisible([])
        coordinator.didRenderVisible([PhotoUID(volumeID: "other", nodeID: "unknown")])
        #expect(readyCount == 0, "Only real known visible photos may acknowledge a placeholder frame")
        coordinator.didRenderVisible(ids)
        coordinator.didRenderVisible(ids)
        #expect(readyCount == 1, "A provisional known-photo frame reports once before any thumbnail")
        #expect(fixture.source.imageReads == 0)
        #expect(ids.allSatisfy { !coordinator.cache.isResident($0) })
        coordinator.presentationSuspended()
        coordinator.allowsPlaceholderContentReady = false
        coordinator.didRenderVisible(ids)
        #expect(readyCount == 1, "Ordinary readiness still requires a resident thumbnail")
        loadThumbnail(ids[0], into: coordinator, source: fixture.source)
        coordinator.didRenderVisible(ids)
        #expect(readyCount == 2)
    }

    @Test func placeholderOnlyFramesNeverReportReadyAndTheFirstLoadedThumbnailReportsOnce() throws {
        let fixture = try Fixture(count: 2)
        defer { fixture.detach() }
        let coordinator = fixture.host.coordinator
        let ids = fixture.source.flatUIDs
        var readyCount = 0
        coordinator.onContentReady = { readyCount += 1 }
        coordinator.didRenderVisible([])
        coordinator.didRenderVisible(ids)
        coordinator.didRenderVisible(ids)
        #expect(readyCount == 0)
        loadThumbnail(ids[1], into: coordinator, source: fixture.source)
        coordinator.didRenderVisible(ids)
        coordinator.didRenderVisible(ids)
        #expect(readyCount == 1)
        coordinator.setDataSource(fixture.source)
        coordinator.didRenderVisible(ids)
        #expect(readyCount == 2)
    }

    @Test func aContentLoadFailureAfterPlaceholderFramesStillSurfaces() throws {
        let fixture = try Fixture()
        defer { fixture.detach() }
        let coordinator = fixture.host.coordinator
        let id = try #require(fixture.source.flatUIDs.first)
        let proxy = GridProxy<PhotoUID>()
        var state = LibraryLoadState.loadingContent(count: 1, usingCachedInventory: false)
        proxy.onContentReady = { _ in state = LibraryLoadPolicy.reduce(state, .firstContentReady) }
        coordinator.connectReadinessProxy(proxy, revision: 1)
        coordinator.didRenderVisible([id])
        #expect(state == .loadingContent(count: 1, usingCachedInventory: false))
        state = LibraryLoadPolicy.reduce(state, .contentLoadFailed(message: "offline"))
        #expect(state == .failed(message: "offline", retryable: true))
    }

    @MainActor
    private struct Fixture {
        let window: VisibilityWindow
        let host: MetalGridScrollHost
        let source: ReadyGridDataSource

        init(count: Int = 1) throws {
            _ = NSApplication.shared
            window = VisibilityWindow()
            source = try ReadyGridDataSource(count: count)
            let device = try #require(MTLCreateSystemDefaultDevice())
            host = try #require(
                MetalGridScrollHost(
                    device: device, dataSource: source,
                    gridProfile: .testRegularTimeline))
            window.contentView = host
        }

        func notifyVisibility() {
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }

        func detach() {
            host.removeFromSuperview()
            window.contentView = nil
        }
    }
}

/// Control the WindowServer input while exercising the real host's notification registration.
@MainActor
final class VisibilityWindow: NSWindow {
    var testOcclusionState: NSWindow.OcclusionState = []
    override var occlusionState: NSWindow.OcclusionState { testOcclusionState }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
    }
}

@MainActor
private final class ReadyGridDataSource: MetalGridDataSource {
    let sectionCounts: [Int]
    let flatUIDs: [PhotoUID]
    private let thumbnail: CGImage
    private(set) var imageReads = 0
    private(set) var prefetchedRequests: [ThumbnailRequest] = []
    var retryable = true
    var unavailableUIDs: Set<PhotoUID> = []
    var onImagesAvailable: (() -> Void)?

    init(count: Int = 1) throws {
        sectionCounts = [count]
        flatUIDs = (0..<count).map {
            PhotoUID(volumeID: "test", nodeID: count == 1 ? "ready-image" : "ready-image-\($0)")
        }
        let context = try #require(
            CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        thumbnail = try #require(context.makeImage())
    }

    func hasImage(for uid: PhotoUID) -> Bool { true }
    func canRetryThumbnail(for uid: PhotoUID) -> Bool { retryable && !unavailableUIDs.contains(uid) }
    func image(for uid: PhotoUID) -> CGImage? {
        imageReads += 1
        return thumbnail
    }
    func warm(_ requests: [ThumbnailRequest]) {}
    func prefetchWarm(_ requests: [ThumbnailRequest]) { prefetchedRequests.append(contentsOf: requests) }
}

@MainActor
private final class UnavailableDrawableView: MTKView {
    override var currentDrawable: (any CAMetalDrawable)? { nil }
}
