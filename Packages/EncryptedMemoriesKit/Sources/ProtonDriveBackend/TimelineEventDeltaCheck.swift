import Foundation
import PhotosCore

extension TimelineEventDelta {
    /// The end of a plan that the caller ran with `resolve`.
    enum Resolution {
        case apply([TimelineSection])
        case fallback(String)
    }

    /// The reason when the planner still asks for reads after `maximumRounds` rounds.
    static let tooManyRounds = "tooManyRounds"

    /// Runs the planner to its answer. It reads what the planner asks for, at most `maximumRounds` times: the details of
    /// links, and the motion of Live Photos. A failed read ends the run with its error; the caller lists then.
    static func resolve(
        _ inputs: Inputs,
        readFacts: @Sendable ([String]) async throws -> [LinkFacts],
        readMotions: @Sendable ([String: [String]]) async throws -> [String: LivePhotoMotion]
    ) async throws -> Resolution {
        var inputs = inputs
        for _ in 0..<maximumRounds {
            switch plan(inputs) {
            case .apply(let sections): return .apply(sections)
            case .fallback(let reason): return .fallback(reason.rawValue)
            case .needs(let needs):
                if !needs.facts.isEmpty {
                    let asked = needs.facts.sorted()
                    let answered = Dictionary(
                        try await readFacts(asked).map { ($0.linkID, $0) }, uniquingKeysWith: { first, _ in first })
                    for id in asked {
                        if let facts = answered[id] { inputs.facts[id] = facts } else { inputs.omitted.insert(id) }
                    }
                }
                if !needs.motions.isEmpty {
                    let read = try await readMotions(needs.motions)
                    for id in needs.motions.keys { inputs.motions[id] = read[id] ?? .unknown }
                }
            }
        }
        // The reads of the last round are in. The plan may still ask: that is more rounds than the bound.
        switch plan(inputs) {
        case .apply(let sections): return .apply(sections)
        case .fallback(let reason): return .fallback(reason.rawValue)
        case .needs: return .fallback(tooManyRounds)
        }
    }

    /// One prepared library contains at most one photo per UID.
    static func byUID(_ items: [PhotoItem]) -> [PhotoUID: PhotoItem] {
        Dictionary(items.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
    }

    static func normalizedByUID(_ items: [PhotoItem], mediaTypeEvidence: [String: String]) -> [PhotoUID: PhotoItem] {
        byUID(items.map { TimelineLocalRebuild.normalizedItem($0, mediaTypeEvidence: mediaTypeEvidence) })
    }

    /// Compares the fields that the saved library keeps. Section order, durations and precise order data
    /// are outside the comparison. A repeated UID cannot count as agreement.
    static func agrees(
        _ planned: [PhotoUID: PhotoItem], with listed: [PhotoItem], mediaTypeEvidence: [String: String]
    ) -> Bool {
        planned.count == listed.count && planned == normalizedByUID(listed, mediaTypeEvidence: mediaTypeEvidence)
    }

    /// The motions that the saved library already holds for the Live Photos in `asked`: a saved video that is still one
    /// of the related files. They hold without a read, as the stored motions of a listing do.
    static func storedMotions(asked: [String: [String]], saved: [PhotoItem]) -> [String: LivePhotoMotion] {
        let byID = Dictionary(saved.map { ($0.uid.nodeID, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [String: LivePhotoMotion] = [:]
        for (main, related) in asked {
            guard let item = byID[main], let video = item.relatedVideoID, related.contains(video) else { continue }
            result[main] = item.isLoopingLivePhoto ? .loopingVideo(video) : .video(video)
        }
        return result
    }
}

/// What the event probe after a check answered.
struct TimelineEventDeltaCursorProbe: Sendable, Equatable {
    var cursor: String?
    var scopeAccessLost = false
    var requiresAuthoritativeRefresh = false

    /// Whether the feed moved on from `expected`, or can no longer say. Each of these makes the check worthless.
    func moved(from expected: String) -> Bool {
        scopeAccessLost || requiresAuthoritativeRefresh || cursor != expected
    }
}

/// How a check ended.
enum TimelineEventDeltaCheckOutcome: Equatable, Sendable {
    /// The planner listed the whole library, with its reason.
    case fallback(String)
    /// A change of the event feed came after the listing; the comparison would prove nothing.
    case cursorMoved
    case compared(agrees: Bool, kinds: Set<TimelineEventDeltaQualification.ChangeKind>, hadEvents: Bool)
}

/// What a library load hands to the check of the event delta.
struct TimelineEventDeltaCheckInput: Sendable {
    /// The items that the listing of the load gave.
    let listed: [PhotoItem]
    /// The planner input with the saved library that the load replaced.
    let plan: TimelineEventDelta.Inputs
    /// Whether the load may read the types of Live Photo videos.
    let mayReadMotions: Bool
    let qualification: TimelineEventDeltaQualification
    /// The library that the update of the same load planned from the same events, when it did not use it. The check
    /// compares it with the listing and reads nothing again.
    var planned: [PhotoItem]?

    /// Runs the planner on the events of the listing and compares its result with the listing. The reads are the closures:
    /// the details of links, the videos of Live Photos (the way the update reads them) and the event probe. The probe
    /// runs only after a result, because a reason to list needs no comparison. The comparison and the kinds of change
    /// are the CPU work of the check; the caller runs them off the actor that owns the library.
    func perform(
        readFacts: @Sendable ([String]) async throws -> [TimelineEventDelta.LinkFacts],
        readMotions: @Sendable ([String: [String]]) async throws -> [String: LivePhotoMotion],
        probeCursor: @Sendable () async throws -> TimelineEventDeltaCursorProbe
    ) async throws -> TimelineEventDeltaCheckOutcome {
        let items: [PhotoItem]
        if let planned {
            items = planned
        } else {
            switch try await TimelineEventDelta.resolve(plan, readFacts: readFacts, readMotions: readMotions) {
            case .apply(let sections): items = sections.flatMap(\.items)
            case .fallback(let reason): return .fallback(reason)
            }
        }
        guard try await !probeCursor().moved(from: plan.cursor) else { return .cursorMoved }
        let evidence = plan.mediaTypeEvidence
        let plannedByUID = TimelineEventDelta.byUID(items)
        return .compared(
            agrees: plannedByUID.count == items.count
                && TimelineEventDelta.agrees(plannedByUID, with: listed, mediaTypeEvidence: evidence),
            kinds: TimelineEventDeltaQualification.kinds(
                from: TimelineEventDelta.normalizedByUID(plan.saved, mediaTypeEvidence: evidence), to: plannedByUID),
            hadEvents: plan.pages.contains { !$0.events.isEmpty })
    }
}

/// How the update of the saved library ended.
enum TimelineEventDeltaUpdateOutcome: Sendable {
    /// The new library, its sections and the kinds of change that it contains.
    case items([PhotoItem], sections: [TimelineSection], kinds: Set<TimelineEventDeltaQualification.ChangeKind>)
    /// The planner lists the whole library, with its reason.
    case fallback(String)
}

extension TimelineEventDeltaCheckInput {
    /// Runs the planner on the events and gives the new library with its kinds of change, or the reason to list the whole
    /// library. The caller runs it off the actor that owns the library: it sorts the whole library.
    func update(
        readFacts: @Sendable ([String]) async throws -> [TimelineEventDelta.LinkFacts],
        readMotions: @Sendable ([String: [String]]) async throws -> [String: LivePhotoMotion]
    ) async throws -> TimelineEventDeltaUpdateOutcome {
        let resolution = try await TimelineEventDelta.resolve(plan, readFacts: readFacts, readMotions: readMotions)
        switch resolution {
        case .fallback(let reason): return .fallback(reason)
        case .apply(let sections):
            let items = sections.flatMap(\.items)
            return .items(
                items, sections: sections,
                kinds: TimelineEventDeltaQualification.kinds(
                    from: TimelineEventDelta.normalizedByUID(plan.saved, mediaTypeEvidence: plan.mediaTypeEvidence),
                    to: TimelineEventDelta.byUID(items)))
        }
    }
}

extension TimelineEventDeltaCheckInput {
    /// The volume, the Photos share and its root folder of the library.
    struct Scope {
        let volumeID: String
        let photosShareID: String
        let photosRootLinkID: String
    }

    /// The input of the check for a listing that a load ran anyway, or nil when nothing is to check: the stored state is
    /// not readable, the check is off or spent for this app version, the cursor moved during the load, a local fact makes
    /// the planner list anyway, the listing read no event page, the store does not hold the library of the cursor that
    /// the events start at, its Live Photo videos were chosen by another rule, or the saved library cannot be read. The
    /// reads run in this order and only as far as needed, so a load that has nothing to check never reads the saved
    /// library.
    static func prepare(
        listed: [PhotoItem], pages: [VolumeEventPage], cachedEventToken: String, startEventToken: String,
        endEventToken: String, scope: Scope, conditions: TimelineEventDelta.Conditions,
        mediaTypeEvidence: [String: String], mayReadMotions: Bool, qualification: TimelineEventDeltaQualification?,
        storedValidationToken: () -> String?, motionRuleIsCurrent: () -> Bool, savedItems: () -> [PhotoItem]?
    ) -> Self? {
        guard let qualification, qualification.mayCheck, endEventToken == startEventToken,
            conditions == TimelineEventDelta.Conditions(), !pages.isEmpty,
            TimelineLocalRebuild.storedInventoryIsOf(
                eventToken: cachedEventToken, storedValidationToken: storedValidationToken()),
            motionRuleIsCurrent(),
            let saved = savedItems()
        else { return nil }
        return Self(
            listed: listed,
            plan: TimelineEventDelta.Inputs(
                volumeID: scope.volumeID, photosShareID: scope.photosShareID,
                photosRootLinkID: scope.photosRootLinkID, saved: saved, pages: pages, cursor: startEventToken,
                conditions: conditions, mediaTypeEvidence: mediaTypeEvidence),
            mayReadMotions: mayReadMotions, qualification: qualification)
    }
}

extension TimelineEventDelta.LinkFacts {
    /// The facts that a Photos link details answer gives. A missing photo section or a missing main photo field leaves
    /// the role unknown; a main photo field without a value names a main photo.
    init(_ metadata: AlbumPhotoMetadata) {
        let role: TimelineEventDelta.Role
        if let photo = metadata.photo, photo.carriesMainPhotoLinkID {
            role = photo.mainPhotoLinkID.map { .related(of: $0) } ?? .main
        } else if metadata.photo?.hasMalformedMainPhotoLinkID == true {
            role = .invalid
        } else {
            role = .unknown
        }
        self.init(
            linkID: metadata.link.linkID ?? "", state: metadata.link.state, type: metadata.link.type, role: role,
            parentLinkID: metadata.link.parentLinkID, captureTime: metadata.photo?.captureTime,
            tags: metadata.photo?.tags,
            relatedLinkIDs: metadata.photo.flatMap { $0.hasCompleteRelatedPhotoLinkIDs ? $0.relatedPhotoLinkIDs : nil })
    }
}

#if DEBUG
    /// The request priorities that a check read with, for a test.
    final class EventDeltaCheckObservation: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [ProtonRequestPriority] = []

        func record(_ priority: ProtonRequestPriority) { lock.withLock { seen.append(priority) } }
        var priorities: [ProtonRequestPriority] { lock.withLock { seen } }
    }
#endif
