import Foundation
import PhotosCore

/// Whether this account may update its saved library from the volume events (`TimelineEventDelta`).
///
/// The delta must first show, on this account and this app version, that it gives the items of a listing. A full
/// listing that runs anyway is checked against the delta in the background: the events that the listing covers, the
/// details of the changed links and the saved library go through the planner, and its result is compared with the
/// listing. The delta may replace a listing only after `requiredMatches` such checks agreed, none disagreed, and every
/// kind of change in it (a photo added, changed or removed) was part of at least one agreeing check. One disagreement
/// turns it off for this app version; a new app version checks again from zero.
///
/// A listing can lag behind a change that the delta has already read, so a disagreement can come from timing alone. The
/// delta then stays off for the version, which is the safe direction. The state counts the disagreements by kind of
/// change, so a pattern shows.
struct TimelineEventDeltaQualification: Codable, Equatable, Sendable {
    static let requiredMatches = 3
    /// Checks of one app version on one device that may end in a comparison or a reason to list without the delta being
    /// allowed. Each check costs up to 13 requests. Once the delta is allowed, the checks go on without this limit: they
    /// are how it stays honest.
    static let maximumChecks = 40
    /// Started checks of one app version on one device that may end without the delta being allowed, whatever their end:
    /// a refused read and a moved cursor count here, and not toward `maximumChecks`. It is above that limit so that
    /// 20 checks without a result still leave room for the 40 that count. The state is written before the first
    /// request of a check, so a check that the app's end interrupts counts, too. A check sends 13 requests at most for
    /// 500 events, and a few more when no cache holds the root key or the cursor moved and the probe reads further
    /// pages; so 60 x 13 = 780 is a typical bound, not a strict one.
    static let maximumAttempts = 60

    /// What a delta does to the library.
    enum ChangeKind: String, CaseIterable, Sendable {
        case added, changed, removed
    }

    /// The app version and build that the counts belong to.
    private(set) var appVersion: String
    /// Checks that ended in a comparison or in a reason to list the whole library. A check whose cursor moved or whose
    /// reads failed does not count.
    private(set) var checks = 0
    /// Checks that started, whatever their end.
    private(set) var attempts = 0
    private(set) var attemptInProgress = false
    /// Agreeing checks whose events were not empty.
    private(set) var matches = 0
    private(set) var mismatches = 0
    /// Agreeing checks that contained each kind of change, by `ChangeKind` raw value.
    private(set) var matchedKinds: [String: Int] = [:]
    /// Disagreeing checks that contained each kind of change, by `ChangeKind` raw value.
    private(set) var mismatchedKinds: [String: Int] = [:]
    /// The details route did not say whether a link is a main photo, so a check cannot work for this version.
    private(set) var roleFieldMissing = false

    init(appVersion: String) {
        self.appVersion = appVersion
    }

    private enum CodingKeys: String, CodingKey {
        case appVersion, checks, attempts, matches, mismatches, matchedKinds, mismatchedKinds, roleFieldMissing
        case attemptInProgress
    }

    /// Reads a state with the fields that every build wrote (`appVersion`, `checks`, `matches`, `mismatches`). A field
    /// that a later build added has a default, so a state that an earlier build of the same version string wrote still
    /// reads: every local build has the same version string, and a state that no longer decoded would keep the check off
    /// for good on that device. A new field of the state must be read this way.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        appVersion = try values.decode(String.self, forKey: .appVersion)
        checks = try values.decode(Int.self, forKey: .checks)
        matches = try values.decode(Int.self, forKey: .matches)
        mismatches = try values.decode(Int.self, forKey: .mismatches)
        attempts = try values.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        attemptInProgress = try values.decodeIfPresent(Bool.self, forKey: .attemptInProgress) ?? false
        matchedKinds = try values.decodeIfPresent([String: Int].self, forKey: .matchedKinds) ?? [:]
        mismatchedKinds = try values.decodeIfPresent([String: Int].self, forKey: .mismatchedKinds) ?? [:]
        roleFieldMissing = try values.decodeIfPresent(Bool.self, forKey: .roleFieldMissing) ?? false
    }

    /// Only the version of a stored state, so a state of another app version is recognized whatever else it holds.
    private struct Header: Decodable {
        let appVersion: String
    }

    /// The state stored for `appVersion`. Nil when the store cannot say what it holds: a read that failed, a state
    /// without a readable version, and a state of this version that cannot be decoded. A check must not run then,
    /// because a fresh state could overwrite a stored switch-off. No state and a state of another app version start at
    /// zero, whatever fields that state has: a later version may change them.
    init?(read: StoredMetaValue, appVersion: String) {
        switch read {
        case .unreadable:
            return nil
        case .absent:
            self.init(appVersion: appVersion)
        case .stored(let text):
            guard let data = text.data(using: .utf8), let header = try? JSONDecoder().decode(Header.self, from: data)
            else { return nil }
            guard header.appVersion == appVersion else {
                self.init(appVersion: appVersion)
                return
            }
            guard let decoded = try? JSONDecoder().decode(Self.self, from: data), decoded.checks >= 0,
                decoded.attempts >= 0, decoded.matches >= 0, decoded.mismatches >= 0
            else { return nil }
            self = decoded
        }
    }

    /// An unresolved reservation invalidates the matches and keeps the checks already spent.
    var withoutCompletedMatches: Self {
        var state = self
        state.matches = 0
        state.matchedKinds = [:]
        return state
    }

    var isOff: Bool { mismatches > 0 }

    /// Whether a listing may start a check: the update is not off and not unusable, and either allowed already or still
    /// within the checks and the attempts that this version may spend.
    var mayCheck: Bool {
        !isOff && !roleFieldMissing && !attemptInProgress
            && (allows([]) || (checks < Self.maximumChecks && attempts < Self.maximumAttempts))
    }

    /// A check starts. It counts whatever its end.
    mutating func recordAttempt() {
        attempts = Self.increment(attempts)
    }

    mutating func beginAttempt() {
        attemptInProgress = true
        recordAttempt()
    }

    mutating func finishAttempt() {
        attemptInProgress = false
    }

    /// Whether a delta with these kinds of change may replace the listing.
    func allows(_ kinds: Set<ChangeKind>) -> Bool {
        !isOff && !attemptInProgress && matches >= Self.requiredMatches
            && kinds.allSatisfy { (matchedKinds[$0.rawValue] ?? 0) > 0 }
    }

    /// An agreeing check. Only a check whose events were not empty counts toward the required matches: a range without
    /// events shows nothing about the update.
    mutating func recordMatch(kinds: Set<ChangeKind>, hadEvents: Bool) {
        checks = Self.increment(checks)
        guard hadEvents else { return }
        matches = Self.increment(matches)
        for kind in kinds { matchedKinds[kind.rawValue] = Self.increment(matchedKinds[kind.rawValue] ?? 0) }
    }

    mutating func recordMismatch(kinds: Set<ChangeKind>) {
        checks = Self.increment(checks)
        mismatches = Self.increment(mismatches)
        for kind in kinds { mismatchedKinds[kind.rawValue] = Self.increment(mismatchedKinds[kind.rawValue] ?? 0) }
    }

    /// A check that ended in a reason to list the whole library. `roleUnknown` means that the details route lacks the
    /// main photo field, which no later check of this version can change.
    mutating func recordFallback(reason: String) {
        checks = Self.increment(checks)
        if reason == TimelineEventDelta.Fallback.roleUnknown.rawValue { roleFieldMissing = true }
    }

    private static func increment(_ value: Int) -> Int { min(value + 1, Int(Int32.max)) }

    /// The text that `store_meta` keeps.
    var stored: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The kinds of change from `saved` to `planned`. Both are compared the way the saved library keeps them.
    static func kinds(
        from before: [PhotoUID: PhotoItem], to after: [PhotoUID: PhotoItem]
    ) -> Set<ChangeKind> {
        var kinds = Set<ChangeKind>()
        if after.keys.contains(where: { before[$0] == nil }) { kinds.insert(.added) }
        if before.keys.contains(where: { after[$0] == nil }) { kinds.insert(.removed) }
        if after.contains(where: { uid, item in before[uid].map { $0 != item } ?? false }) { kinds.insert(.changed) }
        return kinds
    }
}
