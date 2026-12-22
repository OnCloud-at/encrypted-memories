import Foundation
import ProtonDriveSDK

/// Bounded result of one SDK event enumeration. The callback stream can contain any number of
/// events, but the app retains only the cursor and the two invalidation conditions it must act on.
struct SDKEventCursorResult: Sendable, Equatable {
    let cursor: String?
    let requiresAuthoritativeRefresh: Bool
    let scopeAccessLost: Bool
}

enum SDKEventCursorError: LocalizedError {
    case missingCursor
    case scopeAccessLost

    var errorDescription: String? {
        switch self {
        case .missingCursor:
            "The Proton Drive event enumeration completed without a cursor."
        case .scopeAccessLost:
            "Proton Drive refused the event read of this volume."
        }
    }
}

/// Thread-safe cursor reducer for the SDK's streamed event callback.
///
/// Cursor callbacks never write SQLite. `DriveSDKBridge` persists the final cursor only with the
/// timeline inventory after its convergence checks succeed.
final class SDKEventCursorAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var cursor: String?
    private var requiresAuthoritativeRefresh = false
    private var scopeAccessLost = false
    private var firstError: (any Error)?

    init(cursor: String?) {
        self.cursor = cursor
    }

    func receive(_ result: Result<SDKDriveEvent, any Error>) {
        lock.withLock {
            switch result {
            case .failure(let error):
                if firstError == nil { firstError = error }
            case .success(let event):
                switch event.kind {
                case .continuityLost:
                    // A reset invalidates the committable cursor even if another callback failed.
                    requiresAuthoritativeRefresh = true
                case .scopeAccessLost:
                    scopeAccessLost = true
                case .nodeUpdated, .nodeDeleted, .sharedWithMeUpdated, .cursorAdvanced:
                    guard firstError == nil, !requiresAuthoritativeRefresh, !scopeAccessLost else { return }
                    cursor = event.eventId
                }
            }
        }
    }

    var observedContinuityLoss: Bool { lock.withLock { requiresAuthoritativeRefresh } }

    func result() throws -> SDKEventCursorResult {
        try lock.withLock {
            // A lost scope fails this read like any other failed read, so the monitor tries again later.
            if scopeAccessLost { throw SDKEventCursorError.scopeAccessLost }
            if let firstError, !requiresAuthoritativeRefresh, !scopeAccessLost { throw firstError }
            if cursor == nil, !requiresAuthoritativeRefresh, !scopeAccessLost {
                throw SDKEventCursorError.missingCursor
            }
            return SDKEventCursorResult(
                cursor: cursor,
                requiresAuthoritativeRefresh: requiresAuthoritativeRefresh,
                scopeAccessLost: scopeAccessLost
            )
        }
    }
}
