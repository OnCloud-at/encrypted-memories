import Foundation
import PhotosCore

/// The two local revisions that the foreground change token carries behind the server's event cursor: the
/// published media-type evidence and the published order evidence.
struct TimelineLocalRevisions: Equatable, Sendable {
    let mediaType: Int
    let order: Int

    func monitorToken(for cursor: String) -> String {
        "\(cursor)#media=\(mediaType)#order=\(order)"
    }
}

/// Only the in-memory state that supplied the displayed snapshot can establish a basis at launch.
struct TimelineLaunchGeneration: Equatable, Sendable {
    let revisions: TimelineLocalRevisions
    let orderRebuild: UInt64
    let mutation: UInt64
    let checkpoint: UInt64
}

/// What the last persisted timeline load of this backend was built from: the server event cursor of the listing (the
/// raw cursor, without the prefix of the stored validation token) and the local revisions that were current when its
/// sections were grouped.
struct TimelineLoadBasis: Equatable, Sendable {
    let eventToken: String
    let revisions: TimelineLocalRevisions
    /// A launch probes the first saved photo before it knows the current photos root.
    var launchVolumeID: String?

    var launchOrderRebuild: UInt64?

    func forVolume(_ volumeID: String, orderRebuild: UInt64?) -> Self? {
        guard let launchVolumeID else { return self }
        return launchVolumeID == volumeID && launchOrderRebuild == orderRebuild ? self : nil
    }

    static func validatedLaunch(
        storedToken: String?, volumeID: String, probedVolumeID: String, monitorToken: String,
        atRead: TimelineLaunchGeneration, atAcceptance: TimelineLaunchGeneration?
    ) -> Self? {
        guard !volumeID.isEmpty, volumeID == probedVolumeID, atRead == atAcceptance,
            let storedToken, let cursor = LibraryChangeMonitorSeedPolicy.remoteRevision(from: storedToken),
            !cursor.isEmpty, monitorToken == atRead.revisions.monitorToken(for: cursor)
        else { return nil }
        return Self(
            eventToken: cursor, revisions: atRead.revisions, launchVolumeID: volumeID,
            launchOrderRebuild: atRead.orderRebuild)
    }
}

/// Rebuilds the timeline from the local store when only local evidence changed since the last load.
///
/// A media-type or order revision changes the foreground change token, although the server's event cursor is the
/// same. A load then enumerated the whole library again (SDK enumeration, three tag listings) to apply that local
/// evidence. The stored inventory is the result of the last load for that same cursor, so applying the evidence to it
/// gives the same sections without a listing. Every other situation keeps the existing sources.
enum TimelineLocalRebuild {
    /// The facts that decide whether the stored inventory can stand in for a listing.
    struct Conditions {
        let basis: TimelineLoadBasis?
        /// The raw server event cursor of this load.
        let currentEventToken: String
        let currentRevisions: TimelineLocalRevisions
        let local: TimelineEventDelta.Conditions
    }

    /// The facts that need no store read. All of these must hold:
    /// - the last persisted load of this backend ran for the same server event cursor;
    /// - only a local revision differs from that load (a load with nothing changed keeps the existing source);
    /// - no upload, local evidence, restore or continuity recovery needs a listing.
    static func passesConditions(_ conditions: Conditions) -> Bool {
        guard conditions.local.fallback == nil, let basis = conditions.basis,
            basis.eventToken == conditions.currentEventToken,
            basis.revisions != conditions.currentRevisions
        else { return false }
        return true
    }

    /// Whether the stored inventory carries the validation token of this cursor, so it is the result of that load.
    static func storedInventoryIsOf(eventToken: String, storedValidationToken: String?) -> Bool {
        storedValidationToken == TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: eventToken)
    }

    /// The saved library, or nil for a failed read and for a library that holds a photo of another volume. Events and
    /// media-type evidence name a photo by its link ID, which says nothing outside `volumeID`.
    static func savedItems(in store: TimelineMetadataStore?, volumeID: String) -> [PhotoItem]? {
        guard let items = try? store?.cachedTimelineSnapshot()?.sections.flatMap(\.items),
            items.allSatisfy({ $0.uid.volumeID == volumeID })
        else { return nil }
        return items
    }

    /// A Live Photo whose motion is not read: it shows the Live control but names no video. A listing reads the
    /// related types again for it (`LivePhotoMotion.unknown`); a stored copy would keep it unread.
    static func hasUnreadLiveMotion(_ items: [PhotoItem]) -> Bool {
        items.contains { $0.isLivePhoto && $0.relatedVideoID == nil }
    }

    /// The sections to publish, or nil when the existing sources must run. The reads happen in order and only as far
    /// as needed: first the conditions, then the stored token, then the motion rule mark, then the stored items. A
    /// failed or empty read, a stored copy that the current motion rule did not choose, a Live Photo with an unread
    /// motion and a photo that left the library all give nil, so a damaged or incomplete store never replaces a listing.
    static func plan(
        _ conditions: Conditions,
        storedValidationToken: () -> String?,
        motionRuleIsCurrent: () -> Bool,
        storedItems: () throws -> [PhotoItem]?,
        mediaTypeEvidence: () -> [String: String]
    ) -> [TimelineSection]? {
        guard passesConditions(conditions),
            storedInventoryIsOf(
                eventToken: conditions.currentEventToken, storedValidationToken: storedValidationToken()),
            motionRuleIsCurrent()
        else { return nil }
        guard let stored = try? storedItems(), !stored.isEmpty, !hasUnreadLiveMotion(stored),
            !conditions.local.bringsBackPhoto(in: stored)
        else { return nil }
        return sections(from: stored, mediaTypeEvidence: mediaTypeEvidence())
    }

    /// The basis for the next load: the raw cursor and the revisions of a load whose inventory was saved. A load
    /// that was not saved (incomplete enrichment, failed save) leaves no basis, so the next load lists.
    static func basis(
        persistedValidationToken: String?, eventToken: String, revisions: TimelineLocalRevisions, saved: Bool
    ) -> TimelineLoadBasis? {
        guard saved, persistedValidationToken != nil else { return nil }
        return TimelineLoadBasis(eventToken: eventToken, revisions: revisions)
    }

    #if DEBUG
        @TaskLocal static var didSort: (@Sendable () -> Void)?
    #endif

    /// The stored items with the media-type evidence applied, grouped like a listing: one section, canonical order,
    /// no duration (a listing enumerates none, and a save keeps the durations learned later).
    static func sections(from stored: [PhotoItem], mediaTypeEvidence: [String: String]) -> [TimelineSection] {
        #if DEBUG
            didSort?()
        #endif
        let items = stored.map { normalizedItem($0, mediaTypeEvidence: mediaTypeEvidence) }
            .sorted(by: TimelineOrder.areInIncreasingOrder)
        return [TimelineSection(id: "all", date: items.first?.captureTime ?? .distantPast, title: "", items: items)]
    }

    /// The fields of a photo that a listing and the saved inventory can both prove.
    static func normalizedItem(_ item: PhotoItem, mediaTypeEvidence: [String: String]) -> PhotoItem {
        let mediaType = mediaTypeEvidence[item.uid.nodeID] ?? item.mediaType
        var tags = item.tags
        tags.remove(.videos)
        if mediaType.hasPrefix("video/") { tags.insert(.videos) }
        return PhotoItem(
            uid: item.uid,
            captureTime: item.captureTime,
            mediaType: mediaType,
            isLivePhoto: item.isLivePhoto,
            isLoopingLivePhoto: item.isLoopingLivePhoto,
            relatedVideoID: item.relatedVideoID,
            tags: tags,
            burstMemberIDs: item.burstMemberIDs)
    }
}
