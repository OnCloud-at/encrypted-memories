import Foundation
import Observation
import PhotoViewerCore
import PhotosCore

/// Plays the one video that `OnThisDayModel.playingUID` names inside its card. It streams through the same provider
/// and the same playback controller as the viewer, so no second player implementation exists.
@MainActor
@Observable
public final class OnThisDayInlinePlayer {
    public let playback = VideoPlaybackController()
    public private(set) var uid: PhotoUID?

    @ObservationIgnored private var resolution: Task<Void, Never>?
    @ObservationIgnored private var holdsAudioSession = false

    public init() {}

    /// Starts, keeps or stops playback so it matches the model's choice. A new video streams through the host's
    /// provider at that moment, so a provider that arrives after the area appeared plays, too.
    public func follow(_ playingUID: PhotoUID?, streamer: (any VideoStreamProvider)?) {
        guard playingUID != uid else { return }
        stop()
        guard let playingUID else { return }
        uid = playingUID
        // A host without a stream provider cannot play: the attempt fails at once, so no card shows Pause.
        guard let streamer else {
            playback.fail(.streamURLUnavailable, uid: playingUID)
            return
        }
        beginAudioSession()
        playback.setResolving()
        resolution = Task { [weak self] in
            do {
                let stream = try await streamer.makeStreamingAsset(for: playingUID)
                guard let self, !Task.isCancelled, self.uid == playingUID else {
                    stream.close()
                    return
                }
                self.playback.playStreaming(asset: stream.asset, retaining: stream, uid: playingUID)
            } catch {
                guard let self, !Task.isCancelled, self.uid == playingUID else { return }
                self.playback.fail(VideoPlaybackError.classify(error), uid: playingUID)
            }
        }
    }

    /// The video whose attempt is over: it played to its end, or it gave up. Its card then shows the photo and Play
    /// again; the viewer explains a failure.
    public var finishedUID: PhotoUID? {
        guard let uid else { return nil }
        if case .failed = playback.state { return uid }
        return playback.hasPlayedToEnd ? uid : nil
    }

    public func stop() {
        resolution?.cancel()
        resolution = nil
        playback.reset()
        uid = nil
        endAudioSession()
    }

    private func beginAudioSession() {
        #if os(iOS)
            guard !holdsAudioSession else { return }
            holdsAudioSession = true
            VideoAudioSession.begin()
        #endif
    }

    private func endAudioSession() {
        #if os(iOS)
            guard holdsAudioSession else { return }
            holdsAudioSession = false
            VideoAudioSession.end()
        #endif
    }
}
