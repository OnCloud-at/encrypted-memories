import AVFoundation
import Foundation
import Observation
import PhotosCore

/// Interrupted videos stay paused in the open viewer until a person requests Play.
@MainActor
public final class VideoPlaybackStartPolicy {
    private var requiresPlay: Set<PhotoUID> = []

    public init() {}

    public func shouldAutoplay(_ uid: PhotoUID) -> Bool { !requiresPlay.contains(uid) }

    public func didRequestPlay(_ uid: PhotoUID) { requiresPlay.remove(uid) }

    public func interrupted(
        _ error: VideoPlaybackError, uid: PhotoUID, after token: ConnectionLossWait.RestorationToken?,
        hasStartedPlayback: Bool, connection: ConnectionLossWait = .shared
    ) -> (error: VideoPlaybackError, reconnect: ConnectionLossWait.PublishedFailure?) {
        guard hasStartedPlayback, let token, connection.isOfflineOrRestored(since: token) else { return (error, nil) }
        requiresPlay.insert(uid)
        return (.networkUnavailable, .init(uid: uid, after: token))
    }
}

public struct VideoPlaybackDiagnosticEvent: Equatable, Sendable {
    public let name: String
    public let fields: [String: String]
    public let throttleSeconds: TimeInterval

    public init(name: String, fields: [String: String], throttleSeconds: TimeInterval = 0) {
        self.name = name
        self.fields = fields
        self.throttleSeconds = throttleSeconds
    }
}

public typealias VideoPlaybackDiagnosticSink = @MainActor @Sendable (VideoPlaybackDiagnosticEvent) -> Void

/// Owns the single `AVPlayer` and every AVFoundation observation for the video path, and drives the
/// `VideoViewerState` machine. Pulled out of `PhotoViewerModel` so the viewer no longer carries
/// playback wiring - the model only decides *which* source to play; this decides *how it's going*.
///
/// The one rule it enforces (the reason it exists): the UI never gets stuck. Every attached player is
/// guarded by a startup watchdog until it actually reaches `.playing`. Mid-stream stalls surface as
/// `.buffering`, and `failedToPlayToEndTime` maps to a readable error.
@MainActor
@Observable
public final class VideoPlaybackController {
    public private(set) var state: VideoViewerState = .idle
    public private(set) var reconnect: ConnectionLossWait.PublishedFailure?
    public let startPolicy = VideoPlaybackStartPolicy()
    /// The single AVPlayer (streaming or local file). `nil` for images / before a video is attached.
    public private(set) var player: AVPlayer?
    /// True once the attached video played to its end, until the controller resets or another video attaches.
    public private(set) var hasPlayedToEnd = false

    /// Retains the streaming asset + its resource-loader delegate for as long as the player lives
    /// (AVFoundation holds the resource-loader delegate weakly).
    private var streamingAsset: AnyObject?
    private var observations: [NSKeyValueObservation] = []
    private var notificationTokens: [NSObjectProtocol] = []
    private var watchdog: Task<Void, Never>?
    private var watchdogGeneration: UInt64 = 0
    private var currentUID: PhotoUID?
    private var isStreaming = false
    private var hasStartedPlayback = false
    private var reconnectAfter: ConnectionLossWait.RestorationToken?
    private let connection: ConnectionLossWait
    private var attachmentGeneration: UInt64 = 0
    /// The number of players that were ever attached. It only grows, so a test sees an attachment that a later
    /// teardown removed again.
    package private(set) var attachedPlayerCount = 0
    private var attachmentIdentity: VideoPlaybackAttachmentIdentity?
    /// Counts as video playback only while the video plays or waits to play, in an active scene.
    private let playbackHold: LibraryRuntimeActivityHold
    private var playsOrWaitsToPlay = false
    private var sceneIsActive = true

    /// Seconds to wait for initial playback before declaring the attempt stuck. The timer measures startup, not
    /// display readiness.
    private let startupDeadline: TimeInterval
    private let diagnostics: VideoPlaybackDiagnosticSink?

    public init(
        firstFrameDeadline: TimeInterval = 30,
        runtimeState: LibraryRuntimeState = .shared,
        diagnostics: VideoPlaybackDiagnosticSink? = nil
    ) {
        startupDeadline = firstFrameDeadline
        connection = ConnectionLossWait(state: runtimeState)
        playbackHold = LibraryRuntimeActivityHold(.videoPlayback, runtimeState: runtimeState)
        self.diagnostics = diagnostics
    }

    // MARK: - State the model pushes in (resolution phase, before a player exists)

    public func setResolving() { transition(.resolving) }

    /// Resets to idle and tears down any player - used when navigating to a new item or when a
    /// stream-resolve turns out to be an image.
    public func reset() {
        teardown()
        transition(.idle)
    }

    // MARK: - Playback entry points

    /// Attaches a range-streamed asset. The startup watchdog runs once playback is requested.
    public func playStreaming(
        asset: AVURLAsset, retaining: AnyObject, uid: PhotoUID,
        reconnectAfter: ConnectionLossWait.RestorationToken? = nil
    ) {
        teardown()
        self.reconnectAfter = reconnectAfter
        let autoplay = startPolicy.shouldAutoplay(uid)
        setPlaysOrWaitsToPlay(autoplay)
        currentUID = uid
        isStreaming = true
        streamingAsset = retaining
        transition(.preparingStream)
        attach(AVPlayerItem(asset: asset), uid: uid, autoplay: autoplay)
    }

    /// The host reports whether the scene that shows the video is active. Playback in a scene that is not active does
    /// not hold automatic work back.
    public func setSceneActive(_ isActive: Bool) {
        sceneIsActive = isActive
        updatePlaybackHold()
    }

    /// Hard failure (resolution/download path gave up). Shows the error; no player.
    public func fail(
        _ error: VideoPlaybackError, uid: PhotoUID, reconnect: ConnectionLossWait.PublishedFailure? = nil
    ) {
        guard uid == currentUID || currentUID == nil else { return }
        teardownKeepingState()
        self.reconnect = reconnect
        transition(.failed(error))
    }

    // MARK: - Attach + observe

    private func attach(_ item: AVPlayerItem, uid: PhotoUID, autoplay: Bool) {
        hasStartedPlayback = false
        attachedPlayerCount += 1
        let player = AVPlayer(playerItem: item)
        VideoPlaybackTuning.configure(player: player, item: item, isStreaming: isStreaming)
        attachmentGeneration &+= 1
        let identity = VideoPlaybackAttachmentIdentity(
            generation: attachmentGeneration,
            player: player,
            item: item
        )
        attachmentIdentity = identity
        self.player = player
        transition(.buffering(nil))
        logPlayer(item: item, player: player)

        let box = Weak(self)

        observations.append(
            item.observe(\.status, options: [.new, .initial]) { observed, _ in
                let raw = observed.status.rawValue
                let error = observed.error
                Task { @MainActor in
                    box.value?.onStatus(raw, error: error, uid: uid, identity: identity)
                }
            })
        observations.append(
            item.observe(\.duration, options: [.new, .initial]) { observed, _ in
                Task { @MainActor in
                    box.value?.onDurationKnown(of: observed, uid: uid, identity: identity)
                }
            })
        observations.append(
            player.observe(\.timeControlStatus, options: [.new]) { observed, _ in
                let raw = observed.timeControlStatus.rawValue
                Task { @MainActor in
                    box.value?.onTimeControl(observedStatus: raw, uid: uid, identity: identity)
                }
            })

        let center = NotificationCenter.default
        notificationTokens.append(
            center.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
            ) { note in
                let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
                Task { @MainActor in
                    box.value?.onFailedToPlayToEnd(error, uid: uid, identity: identity)
                }
            })
        notificationTokens.append(
            center.addObserver(
                forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
            ) { _ in
                Task { @MainActor in
                    box.value?.onStalled(uid: uid, identity: identity)
                }
            })
        notificationTokens.append(
            center.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
            ) { _ in
                Task { @MainActor in
                    box.value?.onEnded(uid: uid, identity: identity)
                }
            })

        if autoplay {
            startWatchdogIfNeeded(uid: uid, identity: identity)
            player.play()
        }
    }

    // MARK: - Observation handlers

    private func onDurationKnown(
        of item: AVPlayerItem,
        uid: PhotoUID,
        identity: VideoPlaybackAttachmentIdentity
    ) {
        guard isCurrent(uid: uid, identity: identity), isStreaming else { return }
        VideoPlaybackTuning.reportDuration(of: item, to: streamingAsset as? StreamingVideoAsset)
    }

    private func onStatus(
        _ raw: Int,
        error: Error?,
        uid: PhotoUID,
        identity: VideoPlaybackAttachmentIdentity
    ) {
        guard isCurrent(uid: uid, identity: identity), let player else { return }
        logPlayer(item: player.currentItem, player: player, error: error)
        guard
            let next = VideoPlayerItemStatus(rawValue: raw)?
                .nextState(error: error.map(VideoPlaybackError.classify))
        else { return }
        switch next {
        case .ready:
            if player.timeControlStatus != .playing { transition(.ready) }
        case .failed(let playbackError):
            handleFailure(playbackError, uid: uid, identity: identity)
        default:
            break
        }
    }

    /// `timeControlStatus` is authoritative for native play, pause, replay, and waiting. This handler only
    /// mirrors the native state. It never issues play or pause commands.
    private func onTimeControl(
        observedStatus: Int,
        uid: PhotoUID,
        identity: VideoPlaybackAttachmentIdentity
    ) {
        guard isCurrent(uid: uid, identity: identity), let player else { return }
        logPlayer(item: player.currentItem, player: player)
        let status = player.timeControlStatus
        if status != .paused || observedStatus != AVPlayer.TimeControlStatus.paused.rawValue {
            startPolicy.didRequestPlay(uid)
        }
        if status == .playing || observedStatus == AVPlayer.TimeControlStatus.playing.rawValue {
            hasStartedPlayback = true
        }
        switch status {
        case .waitingToPlayAtSpecifiedRate:
            setPlaysOrWaitsToPlay(true)
            transition(.buffering(nil))
            startWatchdogIfNeeded(uid: uid, identity: identity)
        case .playing:
            setPlaysOrWaitsToPlay(true)
            cancelWatchdog()
            transition(.playing)
        case .paused:
            setPlaysOrWaitsToPlay(false)
            cancelWatchdog()
            if state.isBusy { transition(.ready) }
        @unknown default:
            break
        }
    }

    private func onFailedToPlayToEnd(
        _ error: NSError?,
        uid: PhotoUID,
        identity: VideoPlaybackAttachmentIdentity
    ) {
        guard isCurrent(uid: uid, identity: identity) else { return }
        handleFailure(
            error.map(VideoPlaybackError.classify) ?? .playerItemFailed(detail: "failedToPlayToEnd"),
            uid: uid,
            identity: identity
        )
    }

    private func onStalled(uid: PhotoUID, identity: VideoPlaybackAttachmentIdentity) {
        guard isCurrent(uid: uid, identity: identity), let player else { return }
        logPlayer(item: player.currentItem, player: player)
        if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            transition(.buffering(nil))
        }
    }

    private func onEnded(uid: PhotoUID, identity: VideoPlaybackAttachmentIdentity) {
        guard isCurrent(uid: uid, identity: identity) else { return }
        cancelWatchdog()
        setPlaysOrWaitsToPlay(false)
        hasPlayedToEnd = true
        transition(.ready)
    }

    private func isCurrent(uid: PhotoUID, identity: VideoPlaybackAttachmentIdentity) -> Bool {
        guard uid == currentUID,
            identity.generation == attachmentGeneration,
            attachmentIdentity == identity,
            let player,
            let item = player.currentItem
        else { return false }
        return identity.matches(generation: identity.generation, player: player, item: item)
    }

    /// A player-level failure is surfaced directly. We deliberately do not fall back to a full local video
    /// download: that would require a decrypted plaintext temp file, violating the app-wide local E2EE rule.
    private func handleFailure(
        _ error: VideoPlaybackError,
        uid: PhotoUID,
        identity: VideoPlaybackAttachmentIdentity
    ) {
        guard isCurrent(uid: uid, identity: identity) else { return }
        let failure = startPolicy.interrupted(
            error, uid: uid, after: reconnectAfter, hasStartedPlayback: hasStartedPlayback, connection: connection)
        fail(failure.error, uid: uid, reconnect: failure.reconnect)
    }

    // MARK: - Watchdog

    private func startWatchdogIfNeeded(uid: PhotoUID, identity: VideoPlaybackAttachmentIdentity) {
        guard watchdog == nil, !hasStartedPlayback else { return }
        let deadline = startupDeadline
        watchdogGeneration &+= 1
        let generation = watchdogGeneration
        watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(deadline))
            guard let self, !Task.isCancelled else { return }
            guard self.watchdogGeneration == generation else { return }
            self.watchdog = nil
            guard self.isCurrent(uid: uid, identity: identity), !self.hasStartedPlayback,
                self.player?.timeControlStatus != .paused
            else { return }
            self.emitDiagnostics([
                "event": "watchdogTimeout", "deadline": "\(Int(deadline))s",
            ])
            self.handleFailure(.timedOut, uid: uid, identity: identity)
        }
    }

    private func cancelWatchdog() {
        watchdogGeneration &+= 1
        watchdog?.cancel()
        watchdog = nil
    }

    // MARK: - Teardown

    /// Full teardown: stops the player, removes observers, clears state owner.
    public func teardown() {
        reconnect = nil
        reconnectAfter = nil
        hasPlayedToEnd = false
        attachmentGeneration &+= 1
        attachmentIdentity = nil
        cancelWatchdog()
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }
        notificationTokens.removeAll()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        (streamingAsset as? StreamingVideoAsset)?.close()
        streamingAsset = nil
        setPlaysOrWaitsToPlay(false)
        currentUID = nil
        hasStartedPlayback = false
        isStreaming = false
    }

    /// Tears down the player/observers but keeps `currentUID` so a `.failed` state stays attributed to
    /// the right item (used right before transitioning to `.failed`).
    private func teardownKeepingState() {
        let uid = currentUID
        teardown()
        currentUID = uid
    }

    private func setPlaysOrWaitsToPlay(_ value: Bool) {
        playsOrWaitsToPlay = value
        updatePlaybackHold()
    }

    private func updatePlaybackHold() {
        playbackHold.update(isInUse: playsOrWaitsToPlay, sceneIsActive: sceneIsActive)
    }

    // MARK: - State + logging

    private func transition(_ next: VideoViewerState) {
        guard state != next else { return }
        state = next
    }

    private func emitDiagnostics(_ fields: [String: String], throttleSeconds: TimeInterval = 0) {
        diagnostics?(
            VideoPlaybackDiagnosticEvent(
                name: "VideoPlayer",
                fields: fields,
                throttleSeconds: throttleSeconds
            ))
    }

    private func logPlayer(item: AVPlayerItem?, player: AVPlayer, error: Error? = nil) {
        guard let item else { return }
        let loaded = item.loadedTimeRanges
            .map(\.timeRangeValue)
            .map {
                "\(String(format: "%.1f", $0.start.seconds))-\(String(format: "%.1f", ($0.start + $0.duration).seconds))"
            }
            .joined(separator: ",")
        let duration = item.duration.isNumeric ? String(format: "%.1f", item.duration.seconds) : "?"
        emitDiagnostics(
            [
                "status": "\(item.status.rawValue)",
                "timeControl": "\(player.timeControlStatus.rawValue)",
                "bufferEmpty": "\(item.isPlaybackBufferEmpty)",
                "likelyToKeepUp": "\(item.isPlaybackLikelyToKeepUp)",
                "loadedTimeRanges": loaded.isEmpty ? "none" : loaded,
                "duration": duration,
                "state": state.label,
                "error": (error.map(VideoPlaybackError.classify)?.token) ?? state.error?.token ?? "none",
            ], throttleSeconds: 0.3)
    }
}

/// Sendable weak box so the `@Sendable` KVO / notification / progress closures can hop back to a
/// `@MainActor` owner (this controller, the viewer model) without capturing it directly under Swift 6
/// concurrency. All access happens inside a `@MainActor` Task.
package final class Weak<T: AnyObject>: @unchecked Sendable {
    package weak var value: T?
    package init(_ value: T) { self.value = value }
}
