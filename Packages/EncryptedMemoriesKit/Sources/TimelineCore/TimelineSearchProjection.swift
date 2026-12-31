import Observation
import PhotosCore

public struct TimelineSearchProjectionKey: Hashable, Sendable {
    public let sourceRevision: UInt64
    public let query: String
    public let context: TimelineSearchContext
    public let semanticMatches: PhotoSearchMatches?
    public let refinement: TimelineRefinement
    /// Resolved result set of a selected structured suggestion; `nil` for ordinary text search.
    public let requiredUIDs: Set<PhotoUID>?
    public let personID: Int64?
    public let personRevoked: Bool
    /// The photos of the open smart collection; `nil` outside one.
    public let collectionUIDs: Set<PhotoUID>?
    public let collectionID: SmartCollectionID?

    public init(
        sourceRevision: UInt64,
        query: String,
        context: TimelineSearchContext,
        semanticMatches: PhotoSearchMatches?,
        refinement: TimelineRefinement = .all,
        requiredUIDs: Set<PhotoUID>? = nil,
        personID: Int64? = nil,
        personRevoked: Bool = false,
        collectionUIDs: Set<PhotoUID>? = nil,
        collectionID: SmartCollectionID? = nil
    ) {
        self.sourceRevision = sourceRevision
        self.query = query
        self.context = context
        self.semanticMatches = semanticMatches
        self.refinement = refinement
        self.requiredUIDs = requiredUIDs
        self.personID = personID
        self.personRevoked = personRevoked
        self.collectionUIDs = collectionUIDs
        self.collectionID = collectionID
    }
}

/// One authoritative, indexed result for a settled query. Both Apple hosts consume this value instead of
/// independently filtering or flattening the full library during view rendering.
public final class TimelineSearchProjection: Sendable {
    /// A grid awaiting its replacement may keep an ordinary result, never a revoked name match.
    public func retained(for request: TimelineSearchProjectionKey) -> TimelineSearchProjection {
        if key.personID != nil || request.personID != nil {
            guard key.personID == request.personID, !request.personRevoked
            else { return TimelineSearchProjection(key: request, sections: [], revision: revision &+ 4) }
            return self
        }
        guard let ordinary else { return self }
        return key.semanticMatches === request.semanticMatches ? self : ordinary
    }

    private let ordinary: TimelineSearchProjection?
    public let key: TimelineSearchProjectionKey
    public let sections: [TimelineSection]
    public let snapshot: TimelineSnapshot
    /// Stable display order for top-leading filter results. Core builds the reversed array once per projection,
    /// so repeated SwiftUI selection and chrome updates do not allocate another full result array.
    public let presentationItems: [PhotoItem]
    /// False when `presentationItems` lead with file-name matches, so their order is not a date order. Date labels
    /// such as the scroll date label must not describe such a list.
    public let isDateOrdered: Bool
    public let revision: UInt64

    public init(key: TimelineSearchProjectionKey, sections: [TimelineSection], revision: UInt64 = 1) {
        self.key = key
        let filtered = TimelineSearch.filter(
            sections,
            query: key.query,
            context: key.context,
            semanticMatches: key.semanticMatches?.all,
            refinement: key.refinement,
            requiredUIDs: key.requiredUIDs,
            collectionUIDs: key.collectionUIDs,
            collectionID: key.collectionID
        )
        let projection = TimelineContentProjection(sections: filtered)
        self.sections = projection.sections
        snapshot = projection.snapshot
        if key.refinement.isActive || !TimelineSearchQuery(key.query).isEmpty || key.requiredUIDs != nil
            || key.collectionUIDs != nil
            || (key.context.activeFilter != nil && key.context.activeFilter != .all)
        {
            (presentationItems, isDateOrdered) = Self.namesFirst(Array(projection.snapshot.items.reversed()), key: key)
        } else {
            presentationItems = projection.snapshot.items
            isDateOrdered = true
        }
        self.revision = revision
        if key.personID == nil, let matches = key.semanticMatches, matches.hasNameOnly {
            // Keep lexical and independently ranked matches ready while a changed name is resolved.
            let plain = TimelineSearchProjectionKey(
                sourceRevision: key.sourceRevision, query: key.query, context: key.context,
                semanticMatches: matches.ordinary,
                refinement: key.refinement, requiredUIDs: key.requiredUIDs,
                collectionUIDs: key.collectionUIDs)
            ordinary = TimelineSearchProjection(key: plain, sections: filtered, revision: revision &+ 4)
        } else {
            ordinary = nil
        }
    }

    /// For a query that reads as a file name, the photos whose name matches lead, newest first; the other results
    /// follow in their own order. Every other query keeps the date order. The flag is false when both groups exist.
    private static func namesFirst(
        _ items: [PhotoItem], key: TimelineSearchProjectionKey
    ) -> (items: [PhotoItem], isDateOrdered: Bool) {
        guard key.requiredUIDs == nil, let names = key.context.photoNames, !names.isEmpty,
            TimelineSearchQuery.looksLikeFileName(key.query)
        else { return (items, true) }
        let query = TimelineSearchQuery(key.query)
        var named: [PhotoItem] = []
        var others: [PhotoItem] = []
        others.reserveCapacity(items.count)
        for item in items {
            if query.matchesName(of: item.uid, in: names) {
                named.append(item)
            } else {
                others.append(item)
            }
        }
        guard !named.isEmpty, !others.isEmpty else { return (items, true) }
        return (named + others, false)
    }
}

/// Newest-wins worker for large-library search. The scan runs outside UI actors, the previous scan is
/// cooperatively cancelled, and a completion is returned only if no newer request superseded it.
public actor TimelineSearchProjectionCoordinator {
    private var generation: UInt64 = 0
    private var pendingTask: Task<TimelineSearchProjection, Never>?
    private var cachedProjection: TimelineSearchProjection?

    public init() {}

    #if DEBUG
        private var beforeProjection: (@Sendable (TimelineSearchProjectionKey) async -> Void)?

        /// Deterministic overlap seam; release builds retain the normal projection path only.
        init(beforeProjection: @escaping @Sendable (TimelineSearchProjectionKey) async -> Void) {
            self.beforeProjection = beforeProjection
        }
    #endif

    deinit {
        pendingTask?.cancel()
    }

    public func resolve(
        sections: [TimelineSection],
        key: TimelineSearchProjectionKey
    ) async -> TimelineSearchProjection? {
        if cachedProjection?.key == key { return cachedProjection }

        generation &+= 1
        let requestGeneration = generation
        pendingTask?.cancel()
        #if DEBUG
            let beforeProjection = beforeProjection
        #endif
        let task = Task.detached(priority: .userInitiated) {
            #if DEBUG
                await beforeProjection?(key)
            #endif
            // Both grids reserve 4n + 1 for search. Each request owns two such revisions, including its fallback.
            return TimelineSearchProjection(key: key, sections: sections, revision: requestGeneration &* 8 &+ 1)
        }
        pendingTask = task
        let projection = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled, requestGeneration == generation else { return nil }
        cachedProjection = projection
        pendingTask = nil
        return projection
    }

    public func cancel() {
        generation &+= 1
        pendingTask?.cancel()
        pendingTask = nil
        cachedProjection = nil
    }
}

/// The file names a search projection needs: the backend's name index while a text query is active, and nil
/// otherwise. An empty query ends the search in the backend too, so no decrypted names stay outside a search.
@MainActor @Observable public final class TimelineFileNameSearchSource {
    public private(set) var index: PhotoNameIndex?
    private var resolvedQuery = ""

    public init() {}

    /// A result without the requested names could permanently drop a matching selection.
    public func isPending(for query: String) -> Bool { resolvedQuery != query }

    public func load(forQuery query: String, from backend: Any?) async {
        let provider = backend as? any PhotoNameSearchProvider
        if TimelineSearchQuery(query).isEmpty {
            index = nil
            resolvedQuery = query
            await provider?.endPhotoNameSearch()
            return
        }
        let names = await provider?.photoNameIndex()
        guard !Task.isCancelled else { return }
        index = names
        resolvedQuery = query
    }
}

public extension TimelineSnapshot {
    /// Keep selected photos still in the completed result. While a replacement is pending, keep the selection.
    static func retainedSelection(_ selected: Set<PhotoUID>, in completedResult: TimelineSnapshot?) -> Set<PhotoUID> {
        guard let completedResult else { return selected }
        return selected.filter { completedResult.index(of: $0) != nil }
    }
}
