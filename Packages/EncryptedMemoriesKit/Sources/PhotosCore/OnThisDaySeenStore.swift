import Foundation

/// What an account saw of one On This Day day. One record per account; a new day replaces the old one.
public struct OnThisDaySeenRecord: Codable, Equatable, Sendable {
    public var dayID: String
    public var seenUIDs: Set<PhotoUID>
    /// The day on which the calendar control drew attention once.
    public var attentionDayID: String?

    public init(dayID: String, seenUIDs: Set<PhotoUID> = [], attentionDayID: String? = nil) {
        self.dayID = dayID
        self.seenUIDs = seenUIDs
        self.attentionDayID = attentionDayID
    }
}

/// Keeps the On This Day seen record of one account.
public protocol OnThisDaySeenStoring: AnyObject {
    /// The stored record, `absent` only when the account has none, and `unknown` when the read failed. A caller never
    /// writes over an unknown record.
    func record(forAccount accountID: String) -> StoreLookup<OnThisDaySeenRecord>
    /// Returns false when nothing was saved, for example after the account directory was purged.
    @discardableResult
    func save(_ record: OnThisDaySeenRecord, forAccount accountID: String) -> Bool
}

extension Notification.Name {
    /// A seen record changed; the object is the account identifier. Every window's model of that account follows.
    public static let onThisDaySeenRecordChanged = Notification.Name("OnThisDaySeenRecordChanged")
}

/// The seen record sealed in the account directory: it holds photo identities, so it is encrypted with a key of the
/// account and never kept in the app's preferences. Sign-out, account removal and the deletion of local data remove it
/// with the account directory.
///
/// A save after that purge writes nothing, because a write never creates the directory. A save runs on the main actor
/// only while a window shows the account's library; the sign-out purge runs after the account's stores closed. A save
/// that still lands while the purge removes the directory can make that removal fail: the sign-out purge then stays
/// armed and runs again before the next account opens (`BackupLocalDataPurge.Claim`), and no save follows it.
public final class OnThisDaySealedSeenStore: OnThisDaySeenStoring {
    public static let fileName = "on-this-day-seen.sealed"
    private let accountID: String
    private let file: AccountSealedFile

    public init(accountDirectory: URL, accountID: String, keyPassword: String) {
        self.accountID = accountID
        file = AccountSealedFile(
            directory: accountDirectory, name: Self.fileName, accountUID: accountID, keyPassword: keyPassword)
    }

    /// Another account's record is unknown to this store. A file that does not decode is unknown, too.
    public func record(forAccount accountID: String) -> StoreLookup<OnThisDaySeenRecord> {
        guard accountID == self.accountID else { return .unknown }
        switch file.read() {
        case .found(let data):
            return StoreLookup { try JSONDecoder().decode(OnThisDaySeenRecord.self, from: data) }
        case .absent: return .absent
        case .unknown: return .unknown
        }
    }

    @discardableResult
    public func save(_ record: OnThisDaySeenRecord, forAccount accountID: String) -> Bool {
        guard accountID == self.accountID, let data = try? JSONEncoder().encode(record), file.write(data) else {
            return false
        }
        NotificationCenter.default.post(name: .onThisDaySeenRecordChanged, object: accountID)
        return true
    }
}

/// Keeps the seen record of one account between its sealed store and one window: each save is one read of the
/// stored record, one merge with it and one write, so a write never replaces what another window or an earlier
/// launch stored. It never writes over a stored record that could not be read: the record then stays in memory, and
/// the store is read again after `unknownRetryInterval`, after another window saved, or when the app returns to the
/// foreground. A file that reads but never opens stays unknown until sign-out removes it with the account.
public final class OnThisDaySeenRecordKeeper {
    /// How long a failed read stands before the next use reads the store again.
    public static let unknownRetryInterval: TimeInterval = 60

    private let accountID: String
    private let store: OnThisDaySeenStoring
    private let now: () -> Date
    private var lookup: StoreLookup<OnThisDaySeenRecord>?
    private var unknownSince: Date?
    /// What this window last kept; it stands in for the stored record while a save or a read fails.
    private var held: OnThisDaySeenRecord?
    /// True while this keeper writes. The store tells every window of the account before `save` returns, this one too;
    /// that notice must not start another save.
    private var isSaving = false
    /// Counts the notices that the stored record may have changed. Another window can save while this one saves; then
    /// the store holds more than this window wrote, and the next use reads it.
    private var readAgainCount = 0

    public init(accountID: String, store: OnThisDaySeenStoring, now: @escaping () -> Date = Date.init) {
        self.accountID = accountID
        self.store = store
        self.now = now
    }

    /// The record of `dayID`: the stored record of that day joined with what this window kept.
    public func record(dayID: String) -> OnThisDaySeenRecord {
        var record = OnThisDaySeenRecord(dayID: dayID)
        if case .found(let stored) = storedLookup { record.join(stored) }
        if let held { record.join(held) }
        return record
    }

    /// Keeps `record` for this window and, when `saves` is true, saves it joined with the stored record of its day.
    /// Nothing is written while the stored record is unknown, or when the store already holds the joined record.
    public func keep(_ record: OnThisDaySeenRecord, saves: Bool) {
        held = record
        guard saves, !isSaving else { return }
        var joined = record
        switch storedLookup {
        case .unknown:
            return
        case .found(let stored):
            joined.join(stored)
            held = joined
            if stored == joined { return }
        case .absent:
            break
        }
        isSaving = true
        let noticesBefore = readAgainCount
        let saved = store.save(joined, forAccount: accountID)
        isSaving = false
        if saved, readAgainCount == noticesBefore {
            lookup = .found(joined)
            unknownSince = nil
        }
    }

    /// Saves what this window kept for `dayID` and the store does not hold yet, for example once a failed read
    /// recovers.
    public func saveKept(dayID: String, saves: Bool) {
        guard let held, held.dayID == dayID else { return }
        keep(held, saves: saves)
    }

    /// The stored record may have changed: another window saved it, or the app returned to the foreground.
    public func readAgain() {
        lookup = nil
        unknownSince = nil
        readAgainCount &+= 1
    }

    /// Sign-out or another account: forget the record.
    public func reset() {
        readAgain()
        held = nil
    }

    private var storedLookup: StoreLookup<OnThisDaySeenRecord> {
        if let lookup {
            guard case .unknown = lookup, let unknownSince,
                now().timeIntervalSince(unknownSince) >= Self.unknownRetryInterval
            else { return lookup }
        }
        let fresh = store.record(forAccount: accountID)
        lookup = fresh
        if case .unknown = fresh { unknownSince = now() } else { unknownSince = nil }
        return fresh
    }
}

extension OnThisDaySeenRecord {
    /// Adds what `other` saw of the same day. A record of another day adds nothing.
    mutating func join(_ other: OnThisDaySeenRecord) {
        guard other.dayID == dayID else { return }
        seenUIDs.formUnion(other.seenUIDs)
        attentionDayID = attentionDayID ?? other.attentionDayID
    }
}
