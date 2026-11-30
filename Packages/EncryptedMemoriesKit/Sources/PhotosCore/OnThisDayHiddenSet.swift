import Foundation

/// The memories that an account hid from On This Day. A hidden photo stays in the library, in search and in albums; it
/// only no longer shows as a memory. Hiding lasts, so the set has no day.
///
/// Each photo keeps its latest act, hidden or shown again, with the time of the act. Two copies join photo by photo and
/// the later act wins, so of two changes that two windows made while nothing could be written, the one made last stays.
/// An act is always later than the act of the same photo that it replaces, also when the clock went back. At an equal
/// time the later capture time wins, and then hidden, so the join gives the same record in either order.
public struct OnThisDayHiddenSet: SealedRecord {
    public static let sealedFileName = "on-this-day-hidden.sealed"
    public static let changedNotification = Notification.Name.onThisDayHiddenSetChanged

    /// The latest act of one photo, with the photo's capture time, so the list of hidden memories shows the photo's
    /// day without the library.
    public struct Act: Codable, Equatable, Sendable {
        public var isHidden: Bool
        /// When the act was made.
        public var actedAt: Date
        public var captureTime: Date

        public init(isHidden: Bool, actedAt: Date, captureTime: Date) {
            self.isHidden = isHidden
            self.actedAt = actedAt
            self.captureTime = captureTime
        }

        /// The stored names. The record has no version field: a change must keep decoding records of earlier builds.
        enum CodingKeys: String, CodingKey {
            case isHidden, actedAt, captureTime
        }
    }

    /// One hidden photo for the list of hidden memories.
    public struct HiddenPhoto: Equatable, Sendable {
        public let uid: PhotoUID
        public let captureTime: Date

        public init(uid: PhotoUID, captureTime: Date) {
            self.uid = uid
            self.captureTime = captureTime
        }
    }

    /// How much later an act is than the act of the same photo that it replaces when the clock did not move on.
    static let minimumStep: TimeInterval = 0.001

    public private(set) var acts: [PhotoUID: Act]

    /// The stored name of the acts; see `Act.CodingKeys`.
    enum CodingKeys: String, CodingKey {
        case acts
    }

    public init() {
        acts = [:]
    }

    /// The photos that are hidden now.
    public var hiddenUIDs: Set<PhotoUID> {
        Set(acts.compactMap { $0.value.isHidden ? $0.key : nil })
    }

    /// The hidden photos, the latest capture first, then by identity.
    public var hiddenPhotos: [HiddenPhoto] {
        acts.compactMap { uid, act in act.isHidden ? HiddenPhoto(uid: uid, captureTime: act.captureTime) : nil }
            .sorted { first, second in
                guard first.captureTime == second.captureTime else { return first.captureTime > second.captureTime }
                return (first.uid.volumeID, first.uid.nodeID) < (second.uid.volumeID, second.uid.nodeID)
            }
    }

    public func isHidden(_ uid: PhotoUID) -> Bool {
        acts[uid]?.isHidden == true
    }

    /// Hides `uid` at `time`. A photo that is hidden already keeps its act.
    public mutating func hide(_ uid: PhotoUID, capturedAt captureTime: Date, at time: Date) {
        act(on: uid, isHidden: true, captureTime: captureTime, at: time)
    }

    /// Shows `uid` again at `time`. A photo that is not hidden keeps its act.
    public mutating func showAgain(_ uid: PhotoUID, at time: Date) {
        guard let captureTime = acts[uid]?.captureTime else { return }
        act(on: uid, isHidden: false, captureTime: captureTime, at: time)
    }

    /// Adds the acts of `other`; for each photo the later act wins.
    public mutating func join(_ other: OnThisDayHiddenSet) {
        for (uid, theirs) in other.acts { join(uid, theirs) }
    }

    /// Adds `theirs` as the act of `uid` unless the act that the set holds is later.
    public mutating func join(_ uid: PhotoUID, _ theirs: Act) {
        guard let mine = acts[uid] else {
            acts[uid] = theirs
            return
        }
        if Self.wins(theirs, over: mine) { acts[uid] = theirs }
    }

    /// True when the set holds `act` as the act of `uid`, or a later act of `uid`.
    public func holds(_ act: Act, of uid: PhotoUID) -> Bool {
        guard let mine = acts[uid] else { return false }
        return !Self.wins(act, over: mine)
    }

    /// Whether `theirs` replaces `mine` in a join: the later act, then the later capture time, then hidden. The order
    /// is total, so the join gives the same record in either order.
    private static func wins(_ theirs: Act, over mine: Act) -> Bool {
        if theirs.actedAt != mine.actedAt { return theirs.actedAt > mine.actedAt }
        if theirs.captureTime != mine.captureTime { return theirs.captureTime > mine.captureTime }
        return theirs.isHidden && !mine.isHidden
    }

    /// Records a new act only when it changes the photo. It is later than the act that it replaces.
    private mutating func act(on uid: PhotoUID, isHidden: Bool, captureTime: Date, at time: Date) {
        guard self.isHidden(uid) != isHidden else { return }
        let actedAt = acts[uid].map { max(time, $0.actedAt.addingTimeInterval(Self.minimumStep)) } ?? time
        acts[uid] = Act(isHidden: isHidden, actedAt: actedAt, captureTime: captureTime)
    }
}

/// The hidden memories sealed in the account directory.
public typealias OnThisDaySealedHiddenStore = AccountSealedRecordStore<OnThisDayHiddenSet>

extension Notification.Name {
    /// The hidden memories of an account changed; the object is the account identifier.
    public static let onThisDayHiddenSetChanged = Notification.Name("OnThisDayHiddenSetChanged")
}
