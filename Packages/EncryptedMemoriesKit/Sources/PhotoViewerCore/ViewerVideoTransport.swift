import AVFoundation
import Observation
import PhotosCore

/// The playback state and the commands of one video page. The page owns the player and its stream; the viewer's
/// controls read and command the player here.
@MainActor
@Observable
public final class ViewerVideoTransport: Equatable {
    @ObservationIgnored public let player: AVPlayer
    @ObservationIgnored private let beforePlay: @MainActor () -> Void
    /// The person wants playback. It stays true while the video waits for data and while a finger scrubs.
    public private(set) var isPlaying = false
    public private(set) var isScrubbing = false
    public private(set) var duration: Double = 0
    public private(set) var failure: VideoPlaybackError?
    public private(set) var hasStartedPlayback = false
    private var isProgressing = false
    /// The place a running seek goes to. The controls show it instead of the player's time.
    private var target: Double?
    @ObservationIgnored private var seekID = 0
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    public init(player: AVPlayer, beforePlay: @escaping @MainActor () -> Void = {}) {
        self.player = player
        self.beforePlay = beforePlay
        observations = [
            player.observe(\.timeControlStatus) { [weak self] player, _ in
                let status = player.timeControlStatus
                Task { @MainActor in self?.followPlayer(observedStatus: status) }
            }
        ]
        guard let item = player.currentItem else { return }
        observations += [
            item.observe(\.duration, options: .initial) { [weak self] _, _ in
                Task { @MainActor in self?.followItem() }
            },
            item.observe(\.status) { [weak self] _, _ in Task { @MainActor in self?.followItem() } },
        ]
    }

    nonisolated public static func == (lhs: ViewerVideoTransport, rhs: ViewerVideoTransport) -> Bool { lhs === rhs }

    /// The transport that the controls use after a page shows or ends its own. A former page can end after the current one
    /// started, and it never takes the controls from it.
    public static func current(
        _ current: ViewerVideoTransport?, after transport: ViewerVideoTransport, isShown: Bool
    ) -> ViewerVideoTransport? {
        isShown ? transport : current == transport ? nil : current
    }

    public var isLoading: Bool { isPlaying && !isProgressing && !isScrubbing }
    /// The picture moves by itself.
    public var isRunning: Bool { isPlaying && isProgressing && !isScrubbing }

    public var currentTime: Double {
        if let target { return target }
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? clamped(seconds) : 0
    }

    public func play() {
        if duration > 0, currentTime >= duration - 0.05 { seek(to: 0) }
        isPlaying = true
        beforePlay()
        player.play()
    }

    public func pause() {
        isPlaying = false
        player.pause()
    }

    public func togglePlayback() { isPlaying ? pause() : play() }

    public func skip(by seconds: Double) { seek(to: currentTime + seconds) }

    /// While a finger scrubs, the picture waits at each place, and one seek runs at a time: a new one would cancel the
    /// running one, and a fast finger would never see a picture. The next seek goes to the newest place.
    public func seek(to seconds: Double) {
        target = clamped(seconds)
        if isScrubbing {
            player.pause()
            if isSeeking { return }
        }
        startSeek()
    }

    /// The release goes to the exact place at once. A finger that did not move changes nothing.
    public func setScrubbing(_ scrubbing: Bool) {
        guard scrubbing != isScrubbing else { return }
        isScrubbing = scrubbing
        guard !scrubbing, target != nil else { return }
        startSeek()
        if isPlaying { player.play() }
    }

    private func startSeek() {
        guard let target else { return }
        seekID += 1
        isSeeking = true
        let id = seekID
        let tolerance = isScrubbing ? CMTime(value: 1, timescale: 2) : .zero
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance
        ) { [weak self] _ in
            Task { @MainActor in self?.finishSeek(id, to: target) }
        }
    }

    private func finishSeek(_ id: Int, to place: Double) {
        guard id == seekID else { return }
        isSeeking = false
        if target != place {
            startSeek()
        } else if !isScrubbing {
            target = nil
        }
    }

    private func clamped(_ seconds: Double) -> Double {
        max(0, duration > 0 ? min(seconds, duration) : seconds)
    }

    /// The system can pause and resume the player too, for example at the end, in Picture in Picture or for a call.
    private func followPlayer(observedStatus: AVPlayer.TimeControlStatus) {
        let status = player.timeControlStatus
        isProgressing = status == .playing
        if isProgressing || observedStatus == .playing { hasStartedPlayback = true }
        if !isScrubbing { isPlaying = status != .paused }
    }

    private func followItem() {
        guard let item = player.currentItem else { return }
        let seconds = item.duration.seconds
        if seconds.isFinite, seconds > 0 { duration = seconds }
        if item.status == .failed {
            failure = item.error.map(VideoPlaybackError.classify) ?? .playerItemFailed(detail: nil)
        }
    }
}
