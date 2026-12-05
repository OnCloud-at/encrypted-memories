import Foundation
import PhotosCore

/// A Drive scope recovery purge that left data of the lost scope behind. The account stays signed in, so the next
/// opening of the account runs the purge again before it opens any store.
public struct ScopeRecoveryPurgeIncompleteError: Error, Sendable, Equatable {
    public init() {}
}

/// The signed-in sessions whose scope recovery purge has not finished. The marker is written when the recovery starts
/// and removed only after the purge succeeded, so a quit, a crash or a busy file anywhere in between leaves the marker
/// for the next start. It holds the Proton session identifiers (the `uid` of `ProtonSession`, the same strings as the
/// names of the account directories) and nothing else: no key, token, user identifier or path. Only the app's own
/// preferences hold it. Sign-out wipes the preferences domain together with every account directory, which ends the
/// marker too; a new sign-in gets a new session identifier, so an old entry never matches.
enum ScopeRecoveryPurgeMarker {
    static let defaultsKey = "scopeRecovery.pendingPurgeAccounts.v1"
    /// The one static diagnostics key; it carries no account, name or path.
    static let incompleteCounterKey = "scopeRecovery.purgeIncomplete"

    static func isPending(uid: String, defaults: UserDefaults) -> Bool {
        pendingAccounts(defaults).contains(uid)
    }

    static func mark(uid: String, defaults: UserDefaults) {
        var accounts = pendingAccounts(defaults)
        guard !accounts.contains(uid) else { return }
        accounts.append(uid)
        defaults.set(accounts, forKey: defaultsKey)
    }

    static func clear(uid: String, defaults: UserDefaults) {
        let accounts = pendingAccounts(defaults).filter { $0 != uid }
        if accounts.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(accounts, forKey: defaultsKey)
        }
    }

    private static func pendingAccounts(_ defaults: UserDefaults) -> [String] {
        defaults.stringArray(forKey: defaultsKey) ?? []
    }
}
