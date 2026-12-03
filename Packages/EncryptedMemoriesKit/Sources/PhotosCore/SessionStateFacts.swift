import Foundation

/// What a feature needs to know of one settled session state, without the authentication types of the app.
public protocol SessionStateFacts {
    /// The signed-in account; nil without one.
    var signedInID: String? { get }
    /// The start reads the saved session.
    var isCheckingSession: Bool { get }
    /// A sign-in runs.
    var isSigningIn: Bool { get }
    /// The start found a saved session that it could not read; the session stays.
    var savedSessionUnreadable: Bool { get }
}
