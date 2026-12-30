import AppKit
import GridCore
import MetalKit
import PhotosCore
import Testing

@testable import TimelineFeature

/// The grid host beside a sidebar that lies over it. The system reports such a sidebar as the leading safe area and
/// lays the host out for each of its frames. The fixture gives the host's container that safe area and steps it
/// through edges recorded from a real sidebar; a display tick is one `step()`. Nothing waits, and the window is
/// never shown.
@MainActor
@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct MetalGridSidebarFollowHostTests {
    private static let open: CGFloat = 220
    /// The sidebar's edge on every display frame while it opens (220 pt wide).
    private static let openingEdges: [CGFloat] = [
        0, 0, 0, 1, 3, 5, 7, 10, 14, 18, 23, 28, 34, 40, 47, 55, 62, 79, 88, 97, 106, 116, 125, 134, 142, 151, 159,
        167, 174, 181, 187, 193, 198, 203, 207, 211, 216, 218, 219, 220,
    ]
    /// The same sidebar while it closes, every fourth display frame.
    private static let closingEdges: [CGFloat] = [220, 215, 201, 178, 148, 112, 76, 44, 21, 6, 0]

    @Test func theGridStaysOnTheSidebarEdgeAndSettlesOnTheFrameItShowed() throws {
        let fixture = try SafeAreaHostFixture(sidebar: Self.open)
        let host = fixture.host
        let coordinator = host.coordinator
        #expect(coordinator.sidebarObstructionInset == Self.open, "the first layout takes the edge at once")
        #expect(!host.followsSidebar)

        for edges in [Self.closingEdges, Self.openingEdges, Self.closingEdges] {
            var presented: [GridRenderSlot] = []
            for edge in edges.dropFirst() {
                fixture.setSidebar(edge)
                guard host.followsSidebar else { continue }  // the recorded opening rests for two frames first
                presented = coordinator.resizePresentationSlots(viewportSize: host.bounds.size)
                let leading = try #require(presented.first { $0.column == 0 })
                // Beside the sidebar: its edge, the gap that grows with its first 16 points, and the 12 pt margin.
                #expect(abs(leading.rect.minX - (edge + min(16, edge) + 12)) < 0.001, "edge \(edge)")
                host.step()  // a busy Mac moves the sidebar only on every second display tick
                #expect(host.followsSidebar, "one tick without a move does not end the presentation")
            }
            let last = try #require(edges.last)
            for _ in 0..<MetalGridScrollHost.quietTicksBeforeSidebarSettle { host.step() }
            #expect(!host.followsSidebar, "the presentation ends when the sidebar rests")
            #expect(coordinator.sidebarObstructionInset == last)
            let end = coordinator.contentSize().height - host.bounds.height
            #expect(abs(coordinator.scrollOriginY - end) < 1, "a grid at the newest photos stays at the content's end")
            #expect(
                MetalGridCoordinator.maxIndexedRectDelta(source: presented, target: fixture.settledSlots()) < 0.001,
                "the settled grid is the last frame the presentation showed")
        }

        fixture.move(through: Self.openingEdges)
        host.scrollToFlatIndex(10_000)
        coordinator.setPlaceholderReduceMotion(true)
        try #require(fixture.beginZoom())
        try #require(coordinator.releaseZoom(cancelled: false) != nil)
        let before = coordinator.scrollOriginY
        fixture.setSidebar(0)
        try #require(host.followsSidebar)
        let presented = coordinator.resizePresentationSlots(viewportSize: host.bounds.size)
        host.settleSidebarPresentation()
        let centre = CGPoint(x: host.bounds.midX, y: host.bounds.midY)
        let expected = try #require(presented.first { $0.rect.contains(centre) })
        let actual = try #require(fixture.settledSlots().first { $0.rect.contains(centre) })
        #expect(coordinator.blocksPinchMomentum())
        #expect(coordinator.scrollOriginY > before + 1)
        #expect(actual.index == expected.index)
        #expect(abs(actual.rect.midY - expected.rect.midY) < 0.001)
    }

    /// A second toggle during the first: the system puts the sidebar back at once. The grid must show the photos it
    /// showed before the first toggle.
    @Test func aSidebarThatTurnsBackLeavesThePhotosInPlace() throws {
        let fixture = try SafeAreaHostFixture(sidebar: Self.open)
        let host = fixture.host
        let coordinator = host.coordinator
        fixture.move(through: Self.closingEdges)
        fixture.move(through: Self.openingEdges)  // a first full pair ends the launch pin to the newest photos
        let middle = (max(0, coordinator.contentSize().height - host.bounds.height) / 2).rounded()
        coordinator.clipView?.scroll(to: CGPoint(x: 0, y: middle))
        let before = fixture.settledSlots()

        for edge in Self.closingEdges.prefix(4) { fixture.setSidebar(edge) }
        #expect(host.followsSidebar)
        fixture.setSidebar(Self.open)
        for _ in 0..<MetalGridScrollHost.quietTicksBeforeSidebarSettle { host.step() }

        #expect(!host.followsSidebar)
        #expect(coordinator.scrollOriginY == middle)
        #expect(MetalGridCoordinator.maxIndexedRectDelta(source: before, target: fixture.settledSlots()) < 0.001)
    }

    @Test func theFirstLayoutAtAStoredSizeShowsTheNewestPhotos() throws {
        for level in [0, 1, 2, 4, 5] {
            let fixture = try SafeAreaHostFixture(sidebar: Self.open, storedLevel: level)
            let grid = fixture.host.coordinator
            #expect(grid.level == level)
            #expect(!grid.isZoomActive)
            #expect(grid.currentPhase() == nil)
            #expect(abs(grid.scrollOriginY - (grid.contentSize().height - fixture.host.bounds.height)) < 1)
        }
    }

    @Test func crossingTheOverviewBoundaryKeepsTheCommittedScrollThroughLayout() throws {
        for edge in [0, Self.open] {
            let fixture = try SafeAreaHostFixture(sidebar: edge)
            let host = fixture.host
            host.scrollToFlatIndex(10_000)
            for level in [4, 3] {
                host.setLevel(level)
                let grid = host.coordinator
                try #require(grid.level == level)
                let committed = grid.scrollOriginY
                grid.endZoom()
                host.needsLayout = true
                fixture.layout()
                #expect(grid.scrollOriginY == committed, "level \(level), sidebar \(edge)")
            }
        }
    }

    @Test func aSidebarThatMovesDuringAZoomWaitsForItsEnd() throws {
        let fixture = try SafeAreaHostFixture(sidebar: Self.open)
        let host = fixture.host
        let coordinator = host.coordinator
        try #require(fixture.beginZoom())

        fixture.setSidebar(0)
        #expect(!host.followsSidebar)
        #expect(coordinator.sidebarObstructionInset == Self.open, "the zoom keeps the width it began with")

        coordinator.endZoom()
        host.step()
        fixture.layout()
        #expect(host.followsSidebar, "the grid takes the edge when the zoom has ended")
        for _ in 0..<MetalGridScrollHost.quietTicksBeforeSidebarSettle { host.step() }
        try #require(fixture.beginZoom())
        coordinator.scrubZoom(toLevel: 2.5)
        host.removeFromSuperview()
        #expect(!coordinator.isZoomActive)
    }

    /// The window takes over from the zoom and still tracks the new sidebar edge.
    @Test func aWindowResizeTakesOverFromZoomAndAppliesTheSidebarEdge() throws {
        let fixture = try SafeAreaHostFixture(sidebar: Self.open)
        let host = fixture.host
        let coordinator = host.coordinator
        try #require(fixture.beginZoom())
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: fixture.window)
        #expect(!coordinator.isZoomActive)
        #expect(coordinator.presentationResizeActive)
        fixture.setSidebar(0)
        #expect(coordinator.sidebarObstructionInset == Self.open, "the window's resize keeps the grid from following")

        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: fixture.window)
        fixture.layout()
        for _ in 0..<MetalGridScrollHost.quietTicksBeforeSidebarSettle { host.step() }
        #expect(coordinator.sidebarObstructionInset == 0)
    }

    @Test func aWindowResizeTakesOverFromAMovingSidebar() throws {
        let fixture = try SafeAreaHostFixture(sidebar: Self.open)
        let host = fixture.host
        fixture.setSidebar(148)
        #expect(host.followsSidebar)

        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: fixture.window)
        #expect(!host.followsSidebar)
        #expect(host.coordinator.sidebarObstructionInset == 148)
        fixture.setSidebar(180)  // the sidebar is still on its way
        #expect(!host.followsSidebar)
        #expect(host.coordinator.presentationSidebarInset == 180)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: fixture.window)
        #expect(host.coordinator.sidebarObstructionInset == 180)
    }
}

/// A grid host that fills a container whose leading safe area is the sidebar.
@MainActor
private final class SafeAreaHostFixture {
    let window: UnseenWindow
    let host: MetalGridScrollHost
    private let container = NSView()

    init(sidebar: CGFloat, storedLevel: Int? = nil) throws {
        _ = NSApplication.shared
        let device = try #require(MTLCreateSystemDefaultDevice())
        host = try #require(
            MetalGridScrollHost(
                device: device, dataSource: StubMetalGridDataSource(count: 20_000), gridProfile: .testRegularTimeline))
        if let storedLevel { host.setLevel(storedLevel) }
        let frame = NSRect(x: 0, y: 0, width: 1_080, height: 720)
        window = UnseenWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        container.frame = frame
        host.frame = frame
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        window.contentView?.addSubview(container)
        setSidebar(sidebar)
    }

    func setSidebar(_ edge: CGFloat) {
        container.additionalSafeAreaInsets = NSEdgeInsets(top: 0, left: edge, bottom: 0, right: 0)
        layout()
    }

    func layout() { container.layoutSubtreeIfNeeded() }

    func beginZoom() -> Bool {
        host.coordinator.beginZoom(holding: CGPoint(x: host.bounds.midX, y: host.bounds.midY), trigger: .pinch)
    }

    /// Moves the sidebar through `edges` and lets it rest until the grid has settled.
    func move(through edges: [CGFloat]) {
        for edge in edges { setSidebar(edge) }
        for _ in 0..<MetalGridScrollHost.quietTicksBeforeSidebarSettle { host.step() }
    }

    /// The slots of the settled grid in the host's coordinates.
    func settledSlots() -> [GridRenderSlot] {
        let coordinator = host.coordinator
        let plan = coordinator.engine.framePlan(
            level: coordinator.level, viewportSize: coordinator.layoutViewportSize,
            scrollOffset: CGPoint(x: 0, y: coordinator.scrollOriginY), overscan: 0)
        return plan.visibleSlots.map {
            GridRenderSlot(
                index: $0.index, column: $0.column, row: $0.row,
                rect: $0.viewportRect.offsetBy(dx: coordinator.leadingObstructionInset, dy: 0))
        }
    }
}

/// A window the host sees as visible, so its frame pump runs although nobody looks at it.
@MainActor
private final class UnseenWindow: NSWindow {
    override var occlusionState: NSWindow.OcclusionState { [.visible] }
}
