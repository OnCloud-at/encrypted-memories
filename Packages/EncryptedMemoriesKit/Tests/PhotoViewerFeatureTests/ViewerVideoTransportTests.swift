import AVFoundation
import Testing

@testable import PhotoViewerCore

@MainActor
@Suite struct ViewerVideoTransportTests {
    /// A fast finger sees pictures because no seek cancels another one, and its release reaches the exact place. A former
    /// page cannot take the controls from the current one.
    @Test func scrubbingRunsOneSeekAtATimeAndEndsAtTheExactPlace() async {
        let player = SeekRecorder()
        let transport = ViewerVideoTransport(player: player)
        transport.play()
        transport.setScrubbing(true)
        for second in [4.0, 5, 6] { transport.seek(to: second) }
        #expect(player.places == [4])
        #expect(transport.currentTime == 6, "The time line stays under the finger")

        await player.finishSeekAndWaitForTheNext()
        #expect(player.places == [4, 6])
        #expect(player.exact == [false, false])

        transport.seek(to: 7)
        transport.setScrubbing(false)
        #expect(player.places == [4, 6, 7])
        #expect(player.exact.last == true)
        #expect(transport.isPlaying, "Scrubbing keeps the playback")

        let former = ViewerVideoTransport(player: SeekRecorder())
        #expect(ViewerVideoTransport.current(former, after: transport, isShown: true) == transport)
        #expect(ViewerVideoTransport.current(transport, after: former, isShown: false) == transport)
        #expect(ViewerVideoTransport.current(transport, after: transport, isShown: false) == nil)
    }

    @Test func onlyARunningVideoWithoutAnyInputHidesItsControls() {
        func hides(running: Bool = true, touching: Bool = false, info: Bool = false, assistive: Bool = false) -> Bool {
            ViewerChromeIdlePolicy.hidesControls(
                isVideoRunning: running, isTouching: touching, showsInfo: info, usesAssistiveNavigation: assistive)
        }
        #expect(hides())
        #expect(!hides(running: false))
        #expect(!hides(touching: true))
        #expect(!hides(info: true))
        #expect(!hides(assistive: true))
    }
}

/// Records the seeks and lets the test finish them.
private final class SeekRecorder: AVPlayer, @unchecked Sendable {
    var places: [Double] = []
    var exact: [Bool] = []
    private var completion: (@Sendable (Bool) -> Void)?
    private var nextSeek: CheckedContinuation<Void, Never>?

    override func seek(
        to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
        completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        places.append(time.seconds)
        exact.append(toleranceBefore == .zero && toleranceAfter == .zero)
        completion = completionHandler
        nextSeek?.resume()
        nextSeek = nil
    }

    @MainActor func finishSeekAndWaitForTheNext() async {
        await withCheckedContinuation {
            nextSeek = $0
            completion?(true)
        }
    }
}
