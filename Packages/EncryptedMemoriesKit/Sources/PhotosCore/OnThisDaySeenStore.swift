import Foundation

/// What an account saw of one On This Day day. One record per account; a new day replaces the old one.
public struct OnThisDaySeenRecord: SealedRecord {
    public static let sealedFileName = "on-this-day-seen.sealed"
    public static let changedNotification = Notification.Name.onThisDaySeenRecordChanged

    public var dayID: String
    public var seenUIDs: Set<PhotoUID>
    /// The day on which the calendar control drew attention once.
    public var attentionDayID: String?

    public init(dayID: String, seenUIDs: Set<PhotoUID> = [], attentionDayID: String? = nil) {
        self.dayID = dayID
        self.seenUIDs = seenUIDs
        self.attentionDayID = attentionDayID
    }

    /// Adds what `other` saw of the same day. A record of another day adds nothing.
    public mutating func join(_ other: OnThisDaySeenRecord) {
        guard other.dayID == dayID else { return }
        seenUIDs.formUnion(other.seenUIDs)
        attentionDayID = attentionDayID ?? other.attentionDayID
    }
}

/// Keeps the On This Day seen record of one account.
public typealias OnThisDaySeenStoring = any SealedRecordStoring<OnThisDaySeenRecord>
/// The seen record sealed in the account directory.
public typealias OnThisDaySealedSeenStore = AccountSealedRecordStore<OnThisDaySeenRecord>
/// Keeps the seen record of one account between its sealed store and one window.
public typealias OnThisDaySeenRecordKeeper = SealedRecordKeeper<OnThisDaySeenRecord>

extension Notification.Name {
    /// A seen record changed; the object is the account identifier. Every window's model of that account follows.
    public static let onThisDaySeenRecordChanged = Notification.Name("OnThisDaySeenRecordChanged")
}

extension SealedRecordKeeper where Record == OnThisDaySeenRecord {
    /// The record of `dayID`: the stored record of that day joined with what this window kept.
    public func record(dayID: String) -> OnThisDaySeenRecord {
        record(joinedInto: OnThisDaySeenRecord(dayID: dayID))
    }

    /// Saves what this window kept for `dayID` and the store does not hold yet, for example once a failed read
    /// recovers.
    public func saveKept(dayID: String, saves: Bool) {
        saveKept(saves: saves) { $0.dayID == dayID }
    }
}
