import PhotosCore

/// One settled state of the authentication controller and whether it comes from reading the saved session at a start.
/// Only that read can find a session that stays but cannot be read; a failed sign-in or sign-out is no such session.
/// Both apps publish this one value, so a feature that follows the session never sees the single properties change in
/// steps.
public struct ProtonAuthSnapshot: Equatable, Sendable, SessionStateFacts {
    public let state: ProtonAuthState
    public let readsSavedSession: Bool

    public init(state: ProtonAuthState, readsSavedSession: Bool = false) {
        self.state = state
        self.readsSavedSession = readsSavedSession
    }

    public var signedInID: String? { state.session?.uid }
    public var isCheckingSession: Bool { state == .checking }

    public var isSigningIn: Bool {
        if case .authenticating = state { true } else { false }
    }

    public var savedSessionUnreadable: Bool {
        if case .signedOut(let error) = state { readsSavedSession && error != nil } else { false }
    }
}
