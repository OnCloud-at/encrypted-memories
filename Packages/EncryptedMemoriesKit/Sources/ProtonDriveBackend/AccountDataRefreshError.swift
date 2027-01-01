import Foundation
import PhotosCore

/// A refresh failure does not prove that Proton rejected the saved session.
enum AccountDataRefreshError: Int, LocalizedError, CustomNSError, FailureClassifiable {
    case unavailable = 1
    case connectionLost
    case serviceTemporary

    // The SDK preserves the NSError domain and code when it wraps a read error.
    static let errorDomain = "EncryptedMemories.SDKReadRefresh"
    var errorCode: Int { rawValue }
    var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: ""] }

    var failureCause: FailureCause {
        switch self {
        case .unavailable: .unknown
        case .connectionLost: .network
        case .serviceTemporary: .serviceTemporary
        }
    }

    /// The library-open view already supplies the error title and Retry action.
    /// An unclear cause adds no technical detail or unproved reason.
    var errorDescription: String? { "" }
}

enum TokenRefreshOutcome: Sendable, Equatable {
    case refreshed
    case rejected
    case unavailable(AccountDataRefreshError)
}
