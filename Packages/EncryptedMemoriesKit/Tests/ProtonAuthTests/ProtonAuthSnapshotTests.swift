import PhotosCore
import ProtonAuth
import XCTest

/// The facts of one settled authentication state that both apps publish for a feature that follows the session.
final class ProtonAuthSnapshotTests: XCTestCase {
    private let session = ProtonSession(uid: "account-a", accessToken: "at", refreshToken: "rt", keyPassword: "kp")

    /// Only the start's read of the saved session finds a session that stays but cannot be read; a sign-out or a
    /// failed sign-in with an error is none.
    func testOnlyTheStartsReadFindsAnUnreadableSession() {
        XCTAssertTrue(
            ProtonAuthSnapshot(state: .signedOut(error: "unreadable"), readsSavedSession: true)
                .savedSessionUnreadable)
        XCTAssertFalse(ProtonAuthSnapshot(state: .signedOut(error: "keychain")).savedSessionUnreadable)
        XCTAssertFalse(
            ProtonAuthSnapshot(state: .signedOut(error: nil), readsSavedSession: true).savedSessionUnreadable)
        XCTAssertFalse(ProtonAuthSnapshot(state: .signedIn(session), readsSavedSession: true).savedSessionUnreadable)
    }

    func testTheStatesNameTheirFacts() {
        let signedIn = ProtonAuthSnapshot(state: .signedIn(session))
        XCTAssertEqual(signedIn.signedInID, "account-a")
        XCTAssertFalse(signedIn.isCheckingSession)
        XCTAssertFalse(signedIn.isSigningIn)

        let checking = ProtonAuthSnapshot(state: .checking)
        XCTAssertNil(checking.signedInID)
        XCTAssertTrue(checking.isCheckingSession)
        XCTAssertFalse(checking.isSigningIn)

        for progress in [ProtonForkAuthenticator.Progress.requestingLink, .waitingForBrowser, .finalizing] {
            let signingIn = ProtonAuthSnapshot(state: .authenticating(progress))
            XCTAssertTrue(signingIn.isSigningIn, "\(progress)")
            XCTAssertFalse(signingIn.isCheckingSession)
            XCTAssertNil(signingIn.signedInID)
        }

        let signedOut = ProtonAuthSnapshot(state: .signedOut(error: nil))
        XCTAssertNil(signedOut.signedInID)
        XCTAssertFalse(signedOut.isCheckingSession)
        XCTAssertFalse(signedOut.isSigningIn)
        XCTAssertFalse(signedOut.readsSavedSession, "a state comes from the start's read only when the app says so")
    }
}
