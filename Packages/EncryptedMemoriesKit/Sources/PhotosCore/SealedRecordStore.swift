import Foundation

/// A small record of an account that lives in a sealed file of the account directory (`AccountSealedFile`). It holds
/// photo identities, so it is encrypted with a key of the account and never kept in the app's preferences. Two copies
/// join without losing what either holds, so a save of one window never removes what another window or an earlier
/// launch stored.
public protocol SealedRecord: Codable, Equatable, Sendable {
    /// The file name in the account directory, also the purpose that the sealed file authenticates.
    static var sealedFileName: String { get }
    /// Posted after a save; the object is the account identifier. Every window of that account reads the record again.
    static var changedNotification: Notification.Name { get }
    /// Adds what `other` holds.
    mutating func join(_ other: Self)
}

/// Keeps one sealed record of one account.
public protocol SealedRecordStoring<Record>: AnyObject {
    associatedtype Record: SealedRecord
    /// The stored record, `absent` only when the account has none, and `unknown` when the read failed. A caller never
    /// writes over an unknown record.
    func record(forAccount accountID: String) -> StoreLookup<Record>
    /// Returns false when nothing was saved, for example after the account directory was purged.
    @discardableResult
    func save(_ record: Record, forAccount accountID: String) -> Bool
}

/// A record sealed in the account directory. Sign-out, account removal and the deletion of local data remove it with
/// the account directory.
///
/// A save after that purge writes nothing, because a write never creates the directory. A save runs on the main actor
/// while a window shows the account's library or a Settings page shows its hidden memories, and when a window's
/// library model goes away while the account stays signed in; the sign-out purge runs after the account's stores
/// closed. A save that still lands while the purge removes the directory can make that removal fail: the sign-out purge
/// then stays armed and runs again before the next account opens (`BackupLocalDataPurge.Claim`), and no save follows
/// it.
public final class AccountSealedRecordStore<Record: SealedRecord>: SealedRecordStoring {
    public static var fileName: String { Record.sealedFileName }
    private let accountID: String
    private let file: AccountSealedFile

    public init(accountDirectory: URL, accountID: String, keyPassword: String) {
        self.accountID = accountID
        file = AccountSealedFile(
            directory: accountDirectory, name: Record.sealedFileName, accountUID: accountID, keyPassword: keyPassword)
    }

    /// Another account's record is unknown to this store. A file that does not decode is unknown, too.
    public func record(forAccount accountID: String) -> StoreLookup<Record> {
        guard accountID == self.accountID else { return .unknown }
        switch file.read() {
        case .found(let data):
            return StoreLookup { try JSONDecoder().decode(Record.self, from: data) }
        case .absent: return .absent
        case .unknown: return .unknown
        }
    }

    @discardableResult
    public func save(_ record: Record, forAccount accountID: String) -> Bool {
        guard accountID == self.accountID, let data = try? JSONEncoder().encode(record), file.write(data) else {
            return false
        }
        NotificationCenter.default.post(name: Record.changedNotification, object: accountID)
        return true
    }
}

/// Keeps one sealed record of an account between its store and one window: each save is one read of the stored record,
/// one join with it and one write, so a write never replaces what another window or an earlier launch stored. It never
/// writes over a stored record that could not be read: the record then stays in memory, and the store is read again
/// after `unknownRetryInterval`, after another window saved, or when the app returns to the foreground. A file that
/// reads but never opens stays unknown until sign-out removes it with the account.
public final class SealedRecordKeeper<Record: SealedRecord> {
    /// How long a failed read stands before the next use reads the store again.
    public static var unknownRetryInterval: TimeInterval { 60 }

    private let accountID: String
    private let store: any SealedRecordStoring<Record>
    private let now: () -> Date
    private var lookup: StoreLookup<Record>?
    private var unknownSince: Date?
    /// What this window last kept; it stands in for the stored record while a save or a read fails.
    private var held: Record?
    /// True while this keeper writes. The store tells every window of the account before `save` returns, this one too;
    /// that notice must not start another save.
    private var isSaving = false
    /// Counts the notices that the stored record may have changed. Another window can save while this one saves; then
    /// the store holds more than this window wrote, and the next use reads it.
    private var readAgainCount = 0

    public init(accountID: String, store: any SealedRecordStoring<Record>, now: @escaping () -> Date = Date.init) {
        self.accountID = accountID
        self.store = store
        self.now = now
    }

    /// `base` joined with the stored record and with what this window kept.
    public func record(joinedInto base: Record) -> Record {
        var record = base
        if case .found(let stored) = storedLookup { record.join(stored) }
        if let held { record.join(held) }
        return record
    }

    /// True while the stored record could not be read. What this window kept still counts.
    public var storedRecordIsUnknown: Bool {
        if case .unknown = storedLookup { return true }
        return false
    }

    /// The stored record as the store holds it now. After a save that another window's save followed, it is read
    /// again: `keep` returning true proves only that the store held the joined record when it was written.
    public var storedRecord: StoreLookup<Record> { storedLookup }

    /// Keeps `record` for this window and, when `saves` is true, saves it joined with the stored record. Nothing is
    /// written while the stored record is unknown, or when the store already holds the joined record. Returns true when
    /// the store holds the joined record.
    @discardableResult
    public func keep(_ record: Record, saves: Bool) -> Bool {
        held = record
        guard saves, !isSaving else { return false }
        var joined = record
        switch storedLookup {
        case .unknown:
            return false
        case .found(let stored):
            joined.join(stored)
            held = joined
            if stored == joined { return true }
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
        return saved
    }

    /// Saves what this window kept and the store does not hold yet, for example once a failed read recovers. `accepts`
    /// decides whether the kept record still applies.
    public func saveKept(saves: Bool, accepts: (Record) -> Bool = { _ in true }) {
        guard let held, accepts(held) else { return }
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

    private var storedLookup: StoreLookup<Record> {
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
