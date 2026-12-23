import Foundation
import PhotosCore

/// Updates the saved library from the volume events since its cursor, without listing the whole library.
///
/// The planner is pure: it reads the saved items, the event pages, and the details that the caller read for the
/// changed links, and it answers one of three things: the details that are still missing, the new sections, or the
/// reason why the caller must list the whole library. Every case that it cannot show equal to a listing ends in a
/// reason, and the caller then lists the whole library as before.
///
/// What the result equals: for every accepted plan, the items are the items that `DriveSDKBridge.group` builds from a
/// listing of the changed library, in the canonical order, without durations (like `TimelineLocalRebuild`).
///
/// Premise: every change that a listing shows produces an event that names the changed link. A delete event names no
/// kind, so a delete of a link that no saved photo holds (a folder, an album, a photo that left the library earlier)
/// is not read as a removal: the whole library is listed.
enum TimelineEventDelta {
    /// More events than this cost more reads than the listing saves: 500 events are about 4 metadata batches, the
    /// listing of a large library is about 100 requests.
    static let maximumEvents = 500
    static let maximumPages = 20
    /// A plan asks for reads at most this many times: the changed links, the main photos of changed related files,
    /// and the videos of rebuilt Live Photos. A caller that is asked a further time lists the whole library.
    static let maximumRounds = 3

    /// Why the whole library must be listed.
    enum Fallback: String, CaseIterable, Sendable, Error {
        case noSavedLibrary
        case savedItemsInconsistent
        case pendingUploads
        case unmaterializedEvidence
        /// The result contains a photo that waits to leave the listing, or a photo was restored here.
        case trashWaitOrRestore
        case continuityRecovery
        case refreshRequested
        /// No page, a page before the last that says no more events follow, or a last page that says more follow.
        case feedIncomplete
        /// The last page ends at another cursor than the one that the result is saved with.
        case cursorMismatch
        case tooManyPages
        case tooManyEvents
        /// Any event kind other than delete, create, update and metadata update.
        case unhandledEventKind
        /// A link that is not a file, in an event or in its details: a folder or an album.
        case notAFile
        /// A delete event names no kind, so it shows a photo leave the library only when the saved library holds that
        /// link (a photo, its Live Photo video or a frame of its series). Another link can be a folder or an album.
        case deleteOfUnknownLink
        case unknownLinkState
        case foreignOrMissingShare
        /// A changed main photo whose folder is not the Photos root: a listing does not show it.
        case outsidePhotosRoot
        case linkFactMissing
        case incompleteLinkFacts
        /// The details do not say whether the link is a main photo or a related file.
        case roleUnknown
        /// A photo of the saved library is now a related file of another photo.
        case savedPhotoBecameRelated
        case liveRelatedNotSingle
        case burstInvolved
        /// A Live Photo video of the saved library that leaves or changes while its photo stays as it is.
        case motionChangedAlone
        /// A rebuilt photo names a photo of the saved library as its related file, which no event changed.
        case relatedIsSavedPhoto
        /// A Live Photo of the saved library whose video is not known. A listing reads it again; a delta would keep it
        /// unknown, like `TimelineLocalRebuild.hasUnreadLiveMotion`.
        case unreadMotion
        case relatedChainUnresolved
    }

    /// The local facts that can force a listing, for this update and for `TimelineLocalRebuild`.
    struct Conditions: Equatable, Sendable {
        var hasPendingLocalUploads = false
        var hasUnmaterializedLocalEvidence = false
        /// Photos that left the library and that a late listing can still return.
        var photosAwaitingLibrary: Set<PhotoUID> = []
        /// A photo restored here keeps its thumbnail until authoritative admission.
        var hasRestoredPhotos = false
        var continuityRecoveryRequired = false

        /// The reason that holds whatever the new library contains.
        var fallback: Fallback? {
            if continuityRecoveryRequired { return .continuityRecovery }
            if hasPendingLocalUploads { return .pendingUploads }
            if hasUnmaterializedLocalEvidence { return .unmaterializedEvidence }
            return hasRestoredPhotos ? .trashWaitOrRestore : nil
        }

        /// Whether a library built without a listing shows a photo that left. Only a listing can tell whether it is back.
        func bringsBackPhoto(in items: [PhotoItem]) -> Bool {
            !photosAwaitingLibrary.isEmpty && items.contains { photosAwaitingLibrary.contains($0.uid) }
        }
    }

    /// Whether a link is a main photo, which the listing shows, or a related file of a main photo.
    enum Role: Equatable, Sendable {
        case main
        case related(of: String)
        /// The answer did not say.
        case unknown
        case invalid
    }

    /// What one read of a link returned. A nil field is a field that the answer did not carry.
    struct LinkFacts: Equatable, Sendable {
        var linkID: String
        var state: Int?
        var type: Int?
        var role: Role
        var parentLinkID: String?
        var captureTime: Double?
        var tags: [Int]?
        /// Nil when the answer did not carry the complete list of related files.
        var relatedLinkIDs: [String]?

        init(
            linkID: String, state: Int? = 1, type: Int? = 2, role: Role = .main, parentLinkID: String? = nil,
            captureTime: Double? = nil, tags: [Int]? = nil, relatedLinkIDs: [String]? = nil
        ) {
            self.linkID = linkID
            self.state = state
            self.type = type
            self.role = role
            self.parentLinkID = parentLinkID
            self.captureTime = captureTime
            self.tags = tags
            self.relatedLinkIDs = relatedLinkIDs
        }
    }

    struct Inputs {
        var volumeID: String
        var photosShareID: String
        /// The folder of the Photos share that holds the photos of the listing.
        var photosRootLinkID: String
        var saved: [PhotoItem]
        /// Every page of the event feed since the saved cursor, in feed order. The caller reads the first page since the
        /// saved cursor and each later page since the event ID of the page before; the pages do not show it.
        var pages: [VolumeEventPage]
        /// The event cursor that the result is saved with, from the caller's own event probe. The last page must end at
        /// it; a cursor taken from the last page would make this check prove nothing.
        var cursor: String
        var conditions = Conditions()
        /// Details read so far, by link ID.
        var facts: [String: LinkFacts] = [:]
        /// Links that were asked for and that the server did not return.
        var omitted: Set<String> = []
        /// The motion of each Live Photo that was asked for, as the listing path chooses it.
        var motions: [String: LivePhotoMotion] = [:]
        var mediaTypeEvidence: [String: String] = [:]
    }

    struct Needs: Equatable {
        var facts: Set<String> = []
        /// Live Photos without a motion yet, with their one related file.
        var motions: [String: [String]] = [:]
        var isEmpty: Bool { facts.isEmpty && motions.isEmpty }
    }

    enum Outcome {
        case needs(Needs)
        case apply([TimelineSection])
        case fallback(Fallback)
    }

    enum Reduced {
        case removed
        case active
        case ignored
    }

    private static let deleteKind = 0
    /// Delete, create, update and metadata update. The last three say only that the link changed; its state and its
    /// details decide.
    private static let knownKinds = 0...3
    private static let fileType = 2
    private static let activeState = 1
    private static let draftState = 0
    private static let trashedState = 2

    /// Whether Proton's public SDK documents the kind of the event and its link has a known state. Only a delete event
    /// names no state.
    static func isKnown(_ event: VolumeEventPage.Item) -> Bool {
        guard knownKinds.contains(event.eventType) else { return false }
        return event.linkState.map { (draftState...trashedState).contains($0) } ?? (event.eventType == deleteKind)
    }

    static func plan(_ inputs: Inputs) -> Outcome {
        if inputs.saved.isEmpty { return .fallback(.noSavedLibrary) }
        if let reason = inputs.conditions.fallback { return .fallback(reason) }
        let saved = Dictionary(inputs.saved.map { ($0.uid.nodeID, $0) }, uniquingKeysWith: { first, _ in first })
        guard saved.count == inputs.saved.count else { return .fallback(.savedItemsInconsistent) }
        if let reason = feedFallback(inputs.pages, cursor: inputs.cursor) { return .fallback(reason) }
        let events = inputs.pages.flatMap(\.events)

        // The motions and the series that the saved library names.
        var motionOwners: [String: String] = [:]
        for item in inputs.saved {
            if let video = item.relatedVideoID, motionOwners.updateValue(item.uid.nodeID, forKey: video) != nil {
                return .fallback(.motionChangedAlone)
            }
        }
        let seriesIDs = Set(inputs.saved.flatMap(\.burstMemberIDs))

        let reduced: [String: Reduced]
        switch reduce(events, photosShareID: inputs.photosShareID, saved: saved) {
        case .failure(let reason): return .fallback(reason)
        case .success(let value): reduced = value
        }
        var removed = Set(reduced.filter { $0.value == .removed }.keys)
        let touched = Set(reduced.filter { $0.value == .active }.keys)

        // Details of the touched links, then the main photos of the touched related files.
        var needs = Needs()
        var mains = Set<String>()
        for id in touched.sorted() {
            if inputs.omitted.contains(id) { return .fallback(.linkFactMissing) }
            guard let facts = inputs.facts[id] else {
                needs.facts.insert(id)
                continue
            }
            switch classify(facts, isSaved: saved[id] != nil) {
            case .failure(let reason): return .fallback(reason)
            case .success(.removed): removed.insert(id)
            case .success(.ignored): continue
            case .success(.active):
                switch facts.role {
                // The round of the main photos checks the role of a link that does not name another main photo.
                case .main, .unknown: mains.insert(id)
                case .invalid: return .fallback(.incompleteLinkFacts)
                case .related(let main):
                    // A listing would no longer show the saved photo; only the listing can tell where it went.
                    guard saved[id] == nil else { return .fallback(.savedPhotoBecameRelated) }
                    mains.insert(main)
                }
            }
        }
        var mainFacts: [String: LinkFacts] = [:]
        if needs.facts.isEmpty {
            for id in mains.sorted() {
                if inputs.omitted.contains(id) { return .fallback(.linkFactMissing) }
                guard let facts = inputs.facts[id] else {
                    needs.facts.insert(id)
                    continue
                }
                switch facts.role {
                case .main: break
                // A main photo that is itself a related file would need a chain of reads.
                case .related: return .fallback(.relatedChainUnresolved)
                case .unknown: return .fallback(.roleUnknown)
                case .invalid: return .fallback(.incompleteLinkFacts)
                }
                switch classify(facts, isSaved: saved[id] != nil) {
                case .failure(let reason): return .fallback(reason)
                case .success(.removed): removed.insert(id)
                case .success(.ignored): continue
                case .success(.active):
                    // The listing shows the photos of the Photos root only, like the Proton web client's timeline.
                    guard let parent = facts.parentLinkID else { return .fallback(.incompleteLinkFacts) }
                    guard parent == inputs.photosRootLinkID else { return .fallback(.outsidePhotosRoot) }
                    mainFacts[id] = facts
                }
            }
        }
        if !needs.isEmpty { return .needs(needs) }

        var entries: [PhotosListEntry] = []
        for id in mainFacts.keys.sorted() {
            guard let facts = mainFacts[id], let captureTime = facts.captureTime, let tags = facts.tags,
                let related = facts.relatedLinkIDs
            else { return .fallback(.incompleteLinkFacts) }
            guard !tags.contains(PhotosCore.PhotoTag.bursts.rawValue) else { return .fallback(.burstInvolved) }
            if tags.contains(PhotosCore.PhotoTag.livePhotos.rawValue) {
                // The motion is the first video in listing order; the order of the related files is only known
                // from a listing, so a Live Photo with one related file is the case that needs no order.
                guard related.count == 1 else { return .fallback(.liveRelatedNotSingle) }
                if inputs.motions[id] == nil { needs.motions[id] = related }
            }
            entries.append(
                PhotosListEntry(
                    linkID: id, captureTime: captureTime, tags: tags,
                    relatedPhotos: related.map { PhotosListEntry.Related(linkID: $0) }))
        }
        if !needs.isEmpty { return .needs(needs) }

        // A series or a motion that changes with its photo is fine; a series or a motion that changes alone is not.
        let changed = removed.union(mainFacts.keys)
        if !changed.isDisjoint(with: seriesIDs) { return .fallback(.burstInvolved) }
        for id in changed.union(touched) {
            if let owner = motionOwners[id], !changed.contains(owner) { return .fallback(.motionChangedAlone) }
        }
        for entry in entries where entry.isLivePhoto {
            guard let video = entry.relatedLinkIDs.first else { continue }
            if let owner = motionOwners.updateValue(entry.linkID, forKey: video), owner != entry.linkID {
                return .fallback(.motionChangedAlone)
            }
        }
        // A kept Live Photo without a known video: a listing reads its related files again and can find the video.
        let kept = inputs.saved.filter { !removed.contains($0.uid.nodeID) && mainFacts[$0.uid.nodeID] == nil }
        if TimelineLocalRebuild.hasUnreadLiveMotion(kept) { return .fallback(.unreadMotion) }
        // A listing would no longer show a kept photo that a rebuilt photo now names as a related file.
        let keptIDs = Set(kept.map(\.uid.nodeID))
        if entries.contains(where: { $0.relatedLinkIDs.contains(where: keptIDs.contains) }) {
            return .fallback(.relatedIsSavedPhoto)
        }

        let rebuilt = DriveSDKBridge.group(
            entries, volumeID: inputs.volumeID, mediaTypeOverrides: inputs.mediaTypeEvidence,
            motions: inputs.motions, sectionID: "all"
        ).flatMap(\.items)
        let library = kept + rebuilt
        if inputs.conditions.bringsBackPhoto(in: library) { return .fallback(.trashWaitOrRestore) }
        return .apply(TimelineLocalRebuild.sections(from: library, mediaTypeEvidence: inputs.mediaTypeEvidence))
    }

    /// The pages must be the complete feed from the saved cursor to `cursor`.
    private static func feedFallback(_ pages: [VolumeEventPage], cursor: String) -> Fallback? {
        guard let last = pages.last else { return .feedIncomplete }
        if pages.contains(where: \.requiresRefresh) { return .refreshRequested }
        guard pages.allSatisfy(\.isComplete), pages.dropLast().allSatisfy(\.hasMore), !last.hasMore else {
            return .feedIncomplete
        }
        guard last.eventID == cursor else { return .cursorMismatch }
        guard pages.count <= maximumPages else { return .tooManyPages }
        guard pages.reduce(0, { $0 + $1.events.count }) <= maximumEvents else { return .tooManyEvents }
        return nil
    }

    /// The last event of a link decides. An event that the planner cannot read with certainty ends the plan.
    private static func reduce(
        _ events: [VolumeEventPage.Item], photosShareID: String, saved: [String: PhotoItem]
    ) -> Result<[String: Reduced], Fallback> {
        var result: [String: Reduced] = [:]
        // The links that the saved library holds: its photos, their Live Photo videos and their series frames.
        var held: Set<String>?
        for event in events {
            let id = event.linkID
            guard knownKinds.contains(event.eventType) else { return .failure(.unhandledEventKind) }
            switch visibility(of: event, photosShareID: photosShareID) {
            case .failure(let reason): return .failure(reason)
            case .success(let change):
                if event.eventType == deleteKind {
                    if held == nil {
                        held = Set(saved.keys).union(saved.values.compactMap(\.relatedVideoID))
                            .union(saved.values.flatMap(\.burstMemberIDs))
                    }
                    guard held?.contains(id) == true else { return .failure(.deleteOfUnknownLink) }
                }
                if change == .ignored, saved[id] != nil || result[id] == .active {
                    return .failure(.unknownLinkState)
                }
                result[id] = change
            }
        }
        return .success(result)
    }

    static func visibility(
        of event: VolumeEventPage.Item, photosShareID: String, allowsSharelessTrash: Bool = false
    ) -> Result<Reduced, Fallback> {
        // A delete can carry its link ID alone. A share that it names must be the Photos share.
        if let share = event.contextShareID, share != photosShareID { return .failure(.foreignOrMissingShare) }
        if event.eventType == deleteKind {
            if let type = event.linkType, type != fileType { return .failure(.notAFile) }
            return .success(.removed)
        }
        if let type = event.linkType, type != fileType { return .failure(.notAFile) }
        guard event.contextShareID == photosShareID || (allowsSharelessTrash && event.linkState == trashedState)
        else { return .failure(.foreignOrMissingShare) }
        switch event.linkState {
        case nil, activeState?: return .success(.active)
        case trashedState?: return .success(.removed)
        case draftState?: return .success(.ignored)
        default: return .failure(.unknownLinkState)
        }
    }

    /// What a read link is now: removed from the library, not a listed photo, or active.
    private static func classify(_ facts: LinkFacts, isSaved: Bool) -> Result<Reduced, Fallback> {
        guard let type = facts.type else { return .failure(.incompleteLinkFacts) }
        guard type == fileType else { return .failure(.notAFile) }
        switch facts.state {
        case activeState?: return .success(.active)
        case trashedState?: return .success(.removed)
        case draftState?: return isSaved ? .failure(.unknownLinkState) : .success(.ignored)
        case nil: return .failure(.incompleteLinkFacts)
        default: return .failure(.unknownLinkState)
        }
    }
}
