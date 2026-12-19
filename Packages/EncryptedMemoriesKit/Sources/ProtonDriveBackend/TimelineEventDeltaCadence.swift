import Foundation

/// When the saved library must be listed in full although the update from the volume events works.
///
/// The update has no way to heal a wrong result: a photo that it hides or shows wrongly stays so until a listing runs.
/// So a full listing always follows after a fixed number of updates or a fixed time, whichever comes first. The state
/// lives in the timeline store (`store_meta`) with the library that it describes.
struct TimelineEventDeltaCadence: Codable, Equatable, Sendable {
    /// Updates in a row after which the next load lists the whole library.
    static let maximumUpdates = 20
    /// Seconds after which the next load lists the whole library: seven days.
    static let maximumAge: TimeInterval = 7 * 24 * 3600
    /// The update reads at most three rounds of links, one request each when the events name up to `maximumEvents`
    /// links. A listing of this many photos or fewer needs as many requests, so the update saves nothing there.
    static let minimumLibrarySize = 3 * DriveSession.photosListPageSize + 1
    /// More events than one request of link details holds can need several requests in a round.
    static let maximumEvents = 150

    /// Whether the update is cheaper than the listing for a library of `librarySize` photos and `events` events.
    static func savesRequests(librarySize: Int, events: Int) -> Bool {
        librarySize >= minimumLibrarySize && events <= maximumEvents
    }

    /// When the saved library was last listed in full, in seconds since 1970.
    private(set) var listedAt: TimeInterval
    /// Updates that changed the saved library since then.
    private(set) var updates: Int
    /// The latest clock value that a load of this library saw: its listing, an update, or a load from the saved library
    /// or the cache of the SDK. A clock that went back behind it makes the next listing due, so a clock set back by less
    /// than the time that passed since such a load cannot make the seven days longer.
    private(set) var lastSeenAt: TimeInterval

    private enum CodingKeys: String, CodingKey { case listedAt, updates, lastSeenAt }

    /// A listing that saved its library at `now`.
    init(listedAt now: Date) {
        listedAt = now.timeIntervalSince1970
        updates = 0
        lastSeenAt = listedAt
    }

    /// A field that a later build adds is read with a default, so an earlier state still reads.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        listedAt = try values.decode(TimeInterval.self, forKey: .listedAt)
        updates = try values.decode(Int.self, forKey: .updates)
        // The latest time that the state saw cannot be before the listing that it describes.
        lastSeenAt = max(try values.decodeIfPresent(TimeInterval.self, forKey: .lastSeenAt) ?? listedAt, listedAt)
    }

    /// The stored state. No state, an unreadable state and a state with impossible numbers give nil: the library has no
    /// known listing, so the next load lists it.
    init?(stored: String?) {
        guard let stored, let data = stored.data(using: .utf8),
            let decoded = try? JSONDecoder().decode(Self.self, from: data),
            decoded.updates >= 0
        else { return nil }
        self = decoded
    }

    var stored: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Whether the next load must list the whole library. A clock that went back before the latest time that this state
    /// saw, which is never before the last listing, counts as due.
    func isListingDue(now: Date) -> Bool {
        let seconds = now.timeIntervalSince1970
        return updates >= Self.maximumUpdates || seconds < lastSeenAt || seconds - listedAt >= Self.maximumAge
    }

    /// The state after a load at `now` that did not list the library: the count and the listing time stay.
    func seen(now: Date) -> Self {
        var next = self
        next.lastSeenAt = max(lastSeenAt, now.timeIntervalSince1970)
        return next
    }

    /// The state to store after a load that saved its library through `source`, or nil when nothing changes. Only a
    /// listing of the whole library restarts the count: a rebuild from the saved library, a load from the cache of the
    /// SDK and an update list nothing, so they leave the count and the listing time as they are. Without a known
    /// listing, only a listing gives a state.
    static func stored(after source: TimelineInventorySource, previous: String?, now: Date) -> String? {
        if source == .authoritativePhotosList { return Self(listedAt: now).stored }
        guard let cadence = Self(stored: previous) else { return nil }
        return cadence.seen(now: now).stored
    }

    /// The state after one more update at `now`.
    func afterUpdate(now: Date) -> Self {
        var next = self
        next.updates = min(updates + 1, Int(Int32.max))
        next.lastSeenAt = max(lastSeenAt, now.timeIntervalSince1970)
        return next
    }

    /// Whether a load may use the update: the state is known and no listing is due.
    static func allowsUpdate(stored: String?, now: Date) -> Bool {
        guard let cadence = Self(stored: stored) else { return false }
        return !cadence.isListingDue(now: now)
    }

    /// Counts one update before it is used, so a crash after the use never leaves it uncounted. True only when the state
    /// is known, no listing is due, and the new count was written.
    static func claimUpdate(stored: String?, now: Date, write: (String) -> Bool) -> Bool {
        guard let cadence = Self(stored: stored), !cadence.isListingDue(now: now),
            let next = cadence.afterUpdate(now: now).stored
        else { return false }
        return write(next)
    }
}
