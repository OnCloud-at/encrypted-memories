import CoreGraphics
import Foundation
import GridCore
import PhotosCore
import Testing

@testable import MemoriesFeature

@MainActor
@Suite struct OnThisDayInlinePlayerTests {
    @Test func withoutAStreamProviderTheAttemptFailsAtOnce() {
        let player = OnThisDayInlinePlayer()

        player.follow(uid("video"), streamer: nil)

        #expect(player.hasFailed)
        #expect(player.uid == uid("video"))
    }

    /// The provider is read when a video starts, so one that arrives after the area appeared plays.
    @Test func aProviderThatArrivesLaterIsUsedForTheNextVideo() async {
        let player = OnThisDayInlinePlayer()
        player.follow(uid("video"), streamer: nil)
        player.follow(nil, streamer: nil)
        let streamer = WaitingStreamer()

        player.follow(uid("video"), streamer: streamer)

        #expect(!player.hasFailed)
        #expect(player.playback.state == .resolving)
        for _ in 0..<100 where await streamer.requests.isEmpty { await Task.yield() }
        #expect(await streamer.requests == [uid("video")])
        player.stop()
        #expect(player.playback.state == .idle)
        #expect(player.uid == nil)
    }

    @Test func theSameVideoKeepsItsAttemptAndAFailedStreamEndsIt() async {
        let player = OnThisDayInlinePlayer()
        let failing = FailingStreamer()

        player.follow(uid("video"), streamer: failing)
        player.follow(uid("video"), streamer: failing)
        for _ in 0..<200 where !player.hasFailed { await Task.yield() }

        #expect(player.hasFailed)
        #expect(await failing.requests == 1)
    }
}

@MainActor
@Suite struct OnThisDayRevealHighlightTests {
    /// The ring reads the tile's frame again while it shows, so it stays on the tile when the library scrolls,
    /// resizes or rotates, and it ends once the tile leaves the screen.
    @Test func theRingFollowsTheTileAndEndsWhenTheTileLeaves() async throws {
        let proxy = GridProxy<PhotoUID>()
        let tile = TileFrame(CGRect(x: 10, y: 100, width: 80, height: 80))
        proxy.windowFrameForItem = { _ in tile.frame }
        let highlight = OnThisDayRevealHighlight()

        highlight.mark(uid("photo"), in: proxy)
        #expect(try await eventually { highlight.frame == CGRect(x: 10, y: 100, width: 80, height: 80) })

        tile.frame = CGRect(x: 10, y: 40, width: 80, height: 80)
        #expect(try await eventually { highlight.frame == CGRect(x: 10, y: 40, width: 80, height: 80) })

        tile.frame = nil
        #expect(try await eventually { highlight.frame == nil })
    }

    @Test func clearEndsTheMarkAtOnce() async throws {
        let proxy = GridProxy<PhotoUID>()
        proxy.windowFrameForItem = { _ in CGRect(x: 0, y: 0, width: 10, height: 10) }
        let highlight = OnThisDayRevealHighlight()
        highlight.mark(uid("photo"), in: proxy)
        #expect(try await eventually { highlight.frame != nil })

        highlight.clear()

        #expect(highlight.frame == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(highlight.frame == nil)
    }
}

@MainActor
@Suite struct OnThisDayLibraryPlacementTests {
    @Test func theGridKeepsTheAreaHeightOnlyWhileTheAreaShows() {
        let placement = OnThisDayLibraryPlacement()
        placement.areaHeight = 180

        #expect(placement.gridTopAccessoryHeight(isShown: true) == 180)
        #expect(placement.gridTopAccessoryHeight(isShown: false) == 0)
    }

    @Test func everyRevealAsksTheGridAgainAlsoForTheSamePhoto() {
        let placement = OnThisDayLibraryPlacement()
        let proxy = GridProxy<PhotoUID>()

        placement.reveal(uid("photo"), in: proxy)
        let first = placement.revealSignal
        placement.reveal(uid("photo"), in: proxy)

        #expect(placement.revealUID == uid("photo"))
        #expect(placement.revealSignal == first + 1)
    }
}

// MARK: - Fixtures

private func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: id) }

@MainActor
private func eventually(
    timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool
) async throws -> Bool {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: timeout)
    while clock.now < end {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@MainActor
private final class TileFrame {
    var frame: CGRect?
    init(_ frame: CGRect?) { self.frame = frame }
}

private actor WaitingStreamer: VideoStreamProvider {
    private(set) var requests: [PhotoUID] = []

    func makeStreamingAsset(for uid: PhotoUID) async throws -> StreamingVideoAsset {
        requests.append(uid)
        try await Task.sleep(for: .seconds(60))
        throw CancellationError()
    }
}

private actor FailingStreamer: VideoStreamProvider {
    struct Unavailable: Error {}
    private(set) var requests = 0

    func makeStreamingAsset(for uid: PhotoUID) async throws -> StreamingVideoAsset {
        requests += 1
        throw Unavailable()
    }
}

@Suite struct OnThisDayRowLayoutTests {
    @Test func withoutAFoldTheRowKeepsItsMarginsAndSpacing() {
        let row = OnThisDayRowLayout(fold: nil)
        #expect(row.stackFrameWidth == nil)
        #expect(row.spacing == OnThisDayMotion.stackSpacing)
        #expect(row.margin == OnThisDayMotion.rowMargin)
    }

    /// Each stack takes the half before the fold and the gap between two stacks is the fold itself.
    @Test func acrossAFoldEachStackTakesOneHalf() {
        let row = OnThisDayRowLayout(fold: CGRect(x: 410, y: 0, width: 24, height: 300))
        #expect(row.stackFrameWidth == 410)
        #expect(row.spacing == 24)
        #expect(row.margin == 0)
    }

    /// At the largest text sizes the texts need more room than one half: the stack stays inside its half and the
    /// texts wrap.
    @Test func aStackNeverGrowsWiderThanItsHalf() {
        #expect(OnThisDayRowLayout.stackWidth(side: 148, textWidth: 520, limit: 410) == 410)
        // The card and the two cards behind it, 7 points apart.
        let cards: CGFloat = 148 + 2 * 7 * 2
        #expect(OnThisDayRowLayout.stackWidth(side: 148, textWidth: 120, limit: 410) == cards)
        #expect(OnThisDayRowLayout.stackWidth(side: 148, textWidth: 520, limit: nil) == 520)
    }
}
