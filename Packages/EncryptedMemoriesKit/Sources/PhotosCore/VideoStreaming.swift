import AVFoundation
import Foundation

/// A ready-to-play streaming video asset whose bytes are fetched + decrypted on demand (range
/// requests), so playback starts almost immediately instead of waiting for a full download.
///
/// Holds the `AVURLAsset` plus the object that must stay alive for the custom resource loader to
/// keep serving (AVFoundation holds the resource-loader delegate weakly). Keep a strong reference
/// to this for as long as the player is in use.
public final class StreamingVideoAsset: @unchecked Sendable {
    public let asset: AVURLAsset
    private let retained: AnyObject
    private let lock = NSLock()
    private var isClosed = false

    public init(asset: AVURLAsset, retaining: AnyObject) {
        self.asset = asset
        self.retained = retaining
    }

    /// The loader behind this asset, when it can size its read-ahead from the playback duration.
    public var readAheadTuning: (any VideoStreamReadAheadTuning)? { retained as? any VideoStreamReadAheadTuning }

    /// The terminal failed block read of this asset, when the loader proved a lost connection.
    public var playbackInterruption: ConnectionLossWait.PublishedFailure? {
        (retained as? any VideoStreamInterruptionReporting)?.playbackInterruption
    }

    /// Ends this player's loader work even when a running task still retains the loader.
    public func close() {
        let shouldClose = lock.withLock {
            guard !isClosed else { return false }
            isClosed = true
            return true
        }
        if shouldClose { (retained as? any VideoStreamLifetime)?.close() }
    }

    deinit { close() }
}

/// Closes only the work owned by one streaming asset, never its account's shared admission gate.
public protocol VideoStreamLifetime: AnyObject, Sendable {
    func close()
}

/// Publishes connection evidence when a failed demand read is delivered to the player.
public protocol VideoStreamInterruptionReporting: AnyObject, Sendable {
    var playbackInterruption: ConnectionLossWait.PublishedFailure? { get }
}

/// A resource loader that sizes its read-ahead from the clip's own bitrate.
///
/// Only the player knows the duration; only the loader knows the encrypted byte layout. Together they give
/// the average bitrate, which decides how many bytes of read-ahead one second of playback costs. A 4K clip
/// at about 50 Mbit/s needs several times the window of a 1080p clip for the same number of seconds.
public protocol VideoStreamReadAheadTuning: AnyObject, Sendable {
    /// Called once the player reports a numeric duration. Never blocks playback: the extra blocks are warmed
    /// in the background, and AVFoundation alone decides when playback may start.
    func useReadAhead(forPlaybackDuration seconds: Double)
}

/// Signals raised by a `VideoStreamProvider`. `.notAVideo` lets the viewer tell "this item is an
/// image, use the image path" apart from "streaming a real video failed, fall back to download".
public enum VideoStreamError: Error {
    case notAVideo
}

/// Optional backend capability: stream a video with range-based buffering instead of a full
/// download. The viewer uses this when available and falls back to `FullMediaProvider` otherwise,
/// so playback never breaks if streaming setup fails.
public protocol VideoStreamProvider: Sendable {
    func makeStreamingAsset(for uid: PhotoUID) async throws -> StreamingVideoAsset
    /// Fully downloads + caches the clip's encrypted blocks locally (never plaintext), so a subsequent
    /// `makeStreamingAsset` plays instantly from the local encrypted cache. Used after a Live Photo motion request,
    /// unlike streamed timeline videos. Default: no-op.
    func prefetchEncrypted(for uid: PhotoUID) async throws
}

public extension VideoStreamProvider {
    func prefetchEncrypted(for uid: PhotoUID) async throws {}  // optional capability
}
