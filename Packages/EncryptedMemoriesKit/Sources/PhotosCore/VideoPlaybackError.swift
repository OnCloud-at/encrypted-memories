import Foundation

/// An error type of a backend that knows which playback failure it stands for. `VideoPlaybackError.classify` asks it
/// before it falls back to the NSError heuristics, so a failure with a typed cause does not depend on message text.
public protocol VideoPlaybackClassifiable: Error {
    var videoPlaybackError: VideoPlaybackError? { get }
}

/// Every way the native video path can fail, mapped to a stable case so the UI can show a readable
/// reason (never an infinite spinner) and diagnostics can log a consistent token. Mirrors the
/// failure surface Proton Drive Web reports for its streaming preview (broken-video / SW-timeout /
/// first-block-timeout / decrypt failure), translated to AVFoundation terms.
public enum VideoPlaybackError: Error, Equatable, Sendable {
    /// The opened item turned out not to be a video (server/content says image) - caller falls back
    /// to the image path. Not user-visible.
    case notVideo
    /// File/link metadata (size, block map, content key) could not be resolved.
    case metadataUnavailable
    /// AVFoundation reached `.failed` with a codec/format it cannot decode.
    case unsupportedCodec
    /// The host has no way to stream this video (no stream provider). Only a missing capability of the host sets it.
    case streamURLUnavailable
    /// The server answered a byte range with 416. No code path confirms that ranges are missing for good.
    case rangeNotSupported
    /// A typed crypto failure of the backend: a key ring, a message or a key packet that does not decrypt.
    case decryptionFailed
    /// The stored description of the video contradicts itself in a way that no new attempt changes, for example a
    /// negative block size.
    case malformedContent
    /// No network / transport error while fetching bytes.
    case networkUnavailable
    /// Auth expired and could not be refreshed.
    case authExpired
    /// Server returned 429 / quota / rate-limit.
    case quotaOrRateLimited
    /// A local cache/temp file could not be written or read.
    case localFileError
    /// `AVPlayerItem.status` became `.failed` (generic player error) - `detail` carries the AVError.
    case playerItemFailed(detail: String?)
    /// The player never became ready / stalled past the watchdog deadline with no recoverable reason.
    case timedOut
    /// Anything not otherwise classified - `detail` carries the original description.
    case unknown(detail: String?)

    /// Only show a detail when it explains what the person can do.
    public var userMessage: String? {
        switch self {
        case .unsupportedCodec: L10n.string("error.video.unsupported_codec")
        case .authExpired: LibraryLoadFailureMessage.rejectedSession
        default: nil
        }
    }

    /// The stable cause, without diagnostics, for the failure card's accessibility identifier.
    package var cause: String {
        switch self {
        case .notVideo: return "notVideo"
        case .metadataUnavailable: return "metadataUnavailable"
        case .unsupportedCodec: return "unsupportedCodec"
        case .streamURLUnavailable: return "streamURLUnavailable"
        case .rangeNotSupported: return "rangeNotSupported"
        case .decryptionFailed: return "decryptionFailed"
        case .malformedContent: return "malformedContent"
        case .networkUnavailable: return "networkUnavailable"
        case .authExpired: return "authExpired"
        case .quotaOrRateLimited: return "quotaOrRateLimited"
        case .localFileError: return "localFileError"
        case .playerItemFailed: return "playerItemFailed"
        case .timedOut: return "timedOut"
        case .unknown: return "unknown"
        }
    }

    /// Stable token for the `[VideoViewer]`/`[VideoPlayer]` diagnostic `error=` field.
    public var token: String {
        switch self {
        case .playerItemFailed(let detail), .unknown(let detail): "\(cause)(\(detail ?? "-"))"
        default: cause
        }
    }

    /// Whether a "Retry" can work. Only a cause that is confirmed permanent hides it: a codec the player cannot decode,
    /// a file that is not a video, a host without a stream provider, a typed crypto failure, a self-contradicting
    /// description of the video and an unauthorized answer (401), which asks the person to sign in again. An HTTP
    /// answer such as 404, 410 or 416 does not prove that a new attempt fails (an expired stream reference is
    /// renewed), so it keeps Retry.
    public var isRetryable: Bool {
        switch self {
        case .unsupportedCodec, .notVideo, .streamURLUnavailable, .decryptionFailed, .malformedContent, .authExpired:
            return false
        default: return true
        }
    }

    /// The waits before the silent retries of a failure that goes away by itself while the viewer prepares the video.
    public static let silentRetryDelaySchedule: [Duration] = [.seconds(3), .seconds(8), .seconds(20)]

    /// The waits before the silent retries of a failure that goes away by itself: a rate limit, a network failure and a
    /// timeout. The viewer keeps its loading indicator during these waits and shows the failure only when the last retry
    /// fails too. Missing video information (an HTTP 404 or 410 answer) can mean that the video is gone, so it waits once.
    /// A failure of the player, of a local file and an unclear failure show at once, and so does every failure after the
    /// video started to play: the viewer prepares only.
    public var silentRetryDelays: [Duration] {
        switch self {
        case .quotaOrRateLimited, .networkUnavailable, .timedOut: return Self.silentRetryDelaySchedule
        case .metadataUnavailable: return Array(Self.silentRetryDelaySchedule.prefix(1))
        default: return []
        }
    }

    /// Whether another attempt would fail the same way, so the failure shows at once instead of after the silent
    /// retries. A cancellation is no failure to repeat. A device that says it has no network for this app (offline,
    /// cellular data off, roaming off, a call) cannot repeat, also inside a wrapped error (`NSUnderlyingErrorKey`, up to
    /// five levels; a Swift error that is not an `NSError` chain is not unwrapped). Of the other URL errors only the
    /// transport failures that go away by themselves repeat: a timeout, a lost connection, a refused connection and a
    /// failed host lookup. Every other code (a bad or unsupported URL, a refused authentication, a certificate or
    /// secure-connection failure, a blocked insecure connection, too many redirects, undecodable content) is final.
    /// A failed host lookup repeats on purpose: the host of Proton is fixed, so the lookup fails only while the device
    /// changes its network. An error outside the URL domain is decided by its class.
    public static func repeatCannotHelp(_ error: any Error) -> Bool {
        if FailureCancellation.isCancellation(error) { return true }
        let outer = error as NSError
        if firstURLError(in: outer, matching: { noNetworkURLErrorCodes.contains($0.code) }) != nil { return true }
        return outer.domain == NSURLErrorDomain && !recoverableURLErrorCodes.contains(outer.code)
    }

    package static func classifyPlaybackFailure(_ error: any Error) -> Self {
        let failure = classify(error)
        if case .playerItemFailed = failure, isPlaybackConnectionFailure(error) { return .networkUnavailable }
        return failure
    }

    /// Only a native failure that carries a URL connection loss can restart an already playing stream.
    public static func reconnectFailure(
        _ error: (any Error)?, uid: PhotoUID, after token: ConnectionLossWait.RestorationToken?
    ) -> ConnectionLossWait.PublishedFailure? {
        guard let error, let token, isPlaybackConnectionFailure(error),
            classifyPlaybackFailure(error) == .networkUnavailable
        else { return nil }
        return ConnectionLossWait.PublishedFailure(uid: uid, after: token)
    }

    private static func isPlaybackConnectionFailure(_ error: any Error) -> Bool {
        guard let cause = firstURLError(in: error as NSError, matching: { _ in true }) else { return false }
        return ConnectionLossWait.isConnectionFailure(cause)
    }

    private static func firstURLError(in error: NSError, matching matches: (NSError) -> Bool) -> NSError? {
        var current: NSError? = error
        for _ in 0..<5 {
            guard let cause = current else { return nil }
            if cause.domain == NSURLErrorDomain, matches(cause) { return cause }
            current = cause.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }

    private static let noNetworkURLErrorCodes: Set<Int> = [
        NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff,
        NSURLErrorCallIsActive,
    ]

    private static let recoverableURLErrorCodes: Set<Int> = [
        NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost,
        NSURLErrorDNSLookupFailed, NSURLErrorCannotFindHost,
    ]
}

public extension VideoPlaybackError {
    /// Classifies an arbitrary `Error` (NSURLError / Proton API error / AVError) into a playback
    /// error. Kept pure (string/NSError based) so it's unit-testable without AVFoundation. The
    /// network/HTTP heuristics match the codes the app's `DriveSession` raises.
    static func classify(_ error: Error) -> VideoPlaybackError {
        if let typed = (error as? any VideoPlaybackClassifiable)?.videoPlaybackError { return typed }
        let ns = error as NSError

        // URLSession transport failures.
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
                return .networkUnavailable
            default:
                return .networkUnavailable
            }
        }

        // AVFoundation media errors.
        if ns.domain == "AVFoundationErrorDomain" {
            // -11828 fileFormatNotRecognized, -11829 fileFailedToParse, -11833 decoderNotFound,
            // -11850 serverIncorrectlyConfigured. -11839 decoderTemporarilyUnavailable is a state of the moment: it
            // stays a player failure, which keeps Retry.
            let unsupported: Set<Int> = [-11828, -11829, -11833, -11850]
            if unsupported.contains(ns.code) { return .unsupportedCodec }
            return .playerItemFailed(detail: "AV\(ns.code)")
        }

        // Cocoa file errors.
        if ns.domain == NSCocoaErrorDomain {
            return .localFileError
        }

        // HTTP status surfaced by the app's API layer (message contains "HTTP <code>").
        let text = ns.localizedDescription
        if let code = httpStatus(in: text) {
            switch code {
            case 401: return .authExpired
            case 429: return .quotaOrRateLimited
            case 416: return .rangeNotSupported
            case 404, 410: return .metadataUnavailable
            default: break
            }
        }
        let lower = text.lowercased()
        if lower.contains("not a video") || lower.contains("notavideo") { return .notVideo }
        return .unknown(detail: text)
    }

    private static func httpStatus(in text: String) -> Int? {
        guard let range = text.range(of: "HTTP ") else { return nil }
        let tail = text[range.upperBound...].prefix(3)
        return Int(tail)
    }
}
