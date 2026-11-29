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
