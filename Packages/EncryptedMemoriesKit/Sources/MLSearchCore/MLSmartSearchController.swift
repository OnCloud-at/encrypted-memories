import Foundation
import Observation
import PhotosCore

/// Owns the filesystem-access lifetime of a user-picked artifact URL. The default begins/ends
/// the URL's security scope; tests inject counters to prove the scope outlives the install.
public struct MLScopedArtifactAccess: Sendable {
    public let begin: @Sendable (URL) -> Bool
    public let end: @Sendable (URL) -> Void

    public init(begin: @escaping @Sendable (URL) -> Bool, end: @escaping @Sendable (URL) -> Void) {
        self.begin = begin
        self.end = end
    }

    public static let securityScoped = MLScopedArtifactAccess(
        begin: { $0.startAccessingSecurityScopedResource() },
        end: { $0.stopAccessingSecurityScopedResource() }
    )
}

/// Main-actor observation surface over `MLSmartSearchLifecycle`; the single settings view model
/// both platforms bind to. Views read published state and call intents; every decision stays
/// in the lifecycle actor, and no lifecycle work runs on the main actor (intents hop straight
/// into the actor).
@MainActor
@Observable
public final class MLSmartSearchController {
    public private(set) var snapshot: MLSmartSearchSnapshot = .disabled
    /// Identifies a new answer across controllers. A repeated pause with the same stored results needs no reread.
    @ObservationIgnored public private(set) var snapshotRevision: UInt64 = 0
    private static var lastRevision: UInt64 = 0
    public private(set) var presentation = MLSmartSearchPresentation(snapshot: .disabled)
    public private(set) var modelPresentation = MLSmartSearchModelPresentation(snapshot: .disabled)
    public private(set) var availableSearchScopes: [MLSearchScope] = [.all]
    /// The switch between a tap and the lifecycle's answer; it shows the tap at once and never an older state.
    public private(set) var startSwitch = MLSmartSearchStartSwitch()

    @ObservationIgnored private let lifecycle: MLSmartSearchLifecycle
    @ObservationIgnored private let artifactAccess: MLScopedArtifactAccess
    @ObservationIgnored private var observationTask: Task<Void, Never>?

    public init(lifecycle: MLSmartSearchLifecycle, artifactAccess: MLScopedArtifactAccess = .securityScoped) {
        self.lifecycle = lifecycle
        self.artifactAccess = artifactAccess
        observationTask = Task { [weak self, lifecycle] in
            // Attach before startup: restoring stores, refreshing the catalog and loading Core ML
            // may suspend. Every durable transition must reach presentation while that work runs.
            let snapshots = await lifecycle.snapshots()
            let startupTask = Task { await lifecycle.start() }
            defer { startupTask.cancel() }
            for await snapshot in snapshots {
                guard let self else { break }
                self.apply(snapshot)
                let scopes = await lifecycle.availableSearchScopes()
                self.availableSearchScopes = scopes.isEmpty ? [.all] : scopes
            }
        }
    }

    deinit {
        observationTask?.cancel()
    }

    func apply(_ snapshot: MLSmartSearchSnapshot) {
        startSwitch.apply(snapshot)
        let changed = snapshot != self.snapshot
        if case .waiting = snapshot.indexingState, !changed { return }
        Self.lastRevision &+= 1
        snapshotRevision = Self.lastRevision
        guard changed else { return }
        self.snapshot = snapshot
        self.presentation = MLSmartSearchPresentation(snapshot: snapshot)
        self.modelPresentation = MLSmartSearchModelPresentation(snapshot: snapshot)
    }

    // MARK: - Intents (fire-and-forget into the lifecycle actor)

    /// Turns Smart Search on with the model that suits the device language; it downloads without asking.
    public func enableRecommended(preferredLanguages: [String] = Locale.preferredLanguages) {
        let intent = startSwitch.request(on: true)
        Task { [weak self, lifecycle] in
            let accepted = await lifecycle.enableRecommended(preferredLanguages: preferredLanguages, intent: intent)
            if !accepted { self?.startSwitch.refused(intent) }
        }
    }

    /// Turning the switch off again before Smart Search started drops that start.
    public func cancelRecommendedEnable() {
        let intent = startSwitch.request(on: false)
        Task { [lifecycle] in await lifecycle.cancelRecommendedEnable(intent: intent) }
    }

    /// Turns Smart Search on with the chosen model, or switches to it when Smart Search is on.
    public func enable(with id: MLModelID) {
        Task { await lifecycle.enable(with: id) }
    }

    public func select(_ id: MLModelID) {
        Task { await lifecycle.select(id) }
    }

    public func retry() {
        Task { await lifecycle.retry() }
    }

    public func disableAndPurge() {
        Task { await lifecycle.disableAndPurge() }
    }

    /// Install a developer-provided artifact from a user-picked URL. The controller; not any
    /// view owns the filesystem-access lifetime: the security scope stays open until copy,
    /// validation and installation have fully completed inside the lifecycle actor.
    public func installDeveloperModel(from url: URL, for id: MLModelID) {
        let access = artifactAccess
        Task { [lifecycle] in
            let accessing = access.begin(url)
            defer { if accessing { access.end(url) } }
            await lifecycle.installDeveloperModel(from: url, for: id)
        }
    }

    public func noteLibraryChanged() {
        Task { await lifecycle.noteLibraryChanged() }
    }

    public func noteConditionsChanged() {
        Task { await lifecycle.noteConditionsChanged() }
    }

    /// The Smart Search settings are visible: Smart Search that is off reads the signed catalog only then.
    public func noteSettingsVisible() {
        Task { await lifecycle.noteSettingsVisible() }
    }

    /// The underlying lifecycle, for query coordination and host memory-pressure wiring.
    public nonisolated var lifecycleActor: MLSmartSearchLifecycle { lifecycle }
}

/// Debounced, epoch-safe query pipeline for the shared timeline search field.
///
/// Feed it the raw search text; it publishes ranked UIDs (or `nil` when search should
/// not filter; disabled, unavailable, empty query, or a failed query). Out-of-order and
/// stale-epoch responses are discarded, so a model switch can never surface old-epoch results.
@MainActor
@Observable
public final class MLSmartSearchQueryCoordinator {
    /// Ranked result UIDs for `resolvedQuery`, best first. During debounce or evaluation of a
    /// newer `requestedQuery`, the last resolved pair remains available so hosts can keep their currently
    /// committed grid authoritative until that newer query is committed.
    private var result: MLQueryMatches?
    private static let noPeopleMatches = PhotoSearchMatches(rankedUIDs: [])
    public private(set) var isSearching = false
    /// Normalized query currently being resolved, and the exact query that owns the result.
    /// Hosts never combine results with an independently committed lexical query by timing alone.
    public private(set) var requestedQuery: String?
    public private(set) var resolvedQuery: String?
    public private(set) var scope: MLSearchScope = .all
    @ObservationIgnored private let lifecycle: MLSmartSearchLifecycle
    @ObservationIgnored private let debounce: Duration
    /// Memory bound for candidate ranking. The model-calibrated Core policy chooses the final count.
    @ObservationIgnored private let maximumCandidateResults: Int
    private var requestedPerson: FacePersonID?
    private var retainedPeople: MLPeopleQueryIdentity?
    private var resolvedPerson: FacePersonID?
    @ObservationIgnored private var querySequence: UInt64 = 0
    @ObservationIgnored private var pendingTask: Task<Void, Never>?

    public init(
        lifecycle: MLSmartSearchLifecycle,
        initialScope: MLSearchScope = .all,
        debounce: Duration = .milliseconds(300),
        maximumCandidateResults: Int = 400
    ) {
        self.lifecycle = lifecycle
        self.scope = initialScope
        self.debounce = debounce
        self.maximumCandidateResults = maximumCandidateResults
    }

    deinit {
        pendingTask?.cancel()
    }

    /// The form of a search text that the coordinator compares and resolves: without leading and trailing whitespace
    /// and newlines. A host passes its committed text through this before it asks for a result.
    public static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func update(query: String, person: FacePersonID? = nil) {
        retainedPeople = person.map { MLPeopleQueryIdentity(terms: Self.normalized(query), people: [$0]) }
        schedule(query: query, person: person)
    }

    private func schedule(query: String, person: FacePersonID? = nil, isReplay: Bool = false) {
        pendingTask?.cancel()
        querySequence &+= 1
        let sequence = querySequence
        let trimmed = Self.normalized(query)
        requestedPerson = person
        guard !trimmed.isEmpty || person != nil else {
            result = nil
            isSearching = false
            requestedQuery = nil
            resolvedQuery = nil
            return
        }

        requestedQuery = trimmed
        isSearching = true
        let scope = self.scope
        pendingTask = Task { [lifecycle, debounce, maximumCandidateResults] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            if self.retainedPeople == nil, scope == .all {
                let identity = await lifecycle.resolvePeopleQuery(trimmed)
                guard !Task.isCancelled, sequence == self.querySequence else { return }
                self.retainedPeople = identity
            }
            let results: MLQueryMatches?
            do {
                results = try await lifecycle.queryMatches(
                    trimmed, scope: scope, limit: maximumCandidateResults, person: person,
                    retainedPeople: self.retainedPeople, resolvesNames: false)
            } catch {
                guard !Task.isCancelled, sequence == self.querySequence else { return }
                if let identity = self.retainedPeople {
                    if error as? MLSmartSearchQueryError == .staleEpoch && !isReplay {
                        self.schedule(query: trimmed, person: person, isReplay: true)
                        return
                    }
                    results = await lifecycle.deferredPeopleMatches(identity)
                } else {
                    results = nil
                }
            }
            guard !Task.isCancelled, sequence == self.querySequence else { return }
            self.result = results
            self.observeNames(for: trimmed, matches: results)
            self.resolvedQuery = trimmed
            self.resolvedPerson = person
            self.isSearching = false
        }
    }

    /// A retained name match follows the current library even when the text does not change.
    private func observeNames(for text: String, matches: MLQueryMatches?) {
        guard let names = matches?.names else { return }
        let current = withObservationTracking {
            names.valid
        } onChange: { [weak self, weak names] in
            guard let names else { return }
            Task { @MainActor in await self?.refreshNames(for: text, previous: names) }
        }
        if !current { Task { [weak self] in await self?.refreshNames(for: text, previous: names) } }
    }

    private func refreshNames(for text: String, previous: MLNameRevision) async {
        guard requestedQuery == text, result?.names === previous else { return }
        schedule(query: text, person: requestedPerson)
    }

    /// A committed query keeps its result while the next query resolves. Revocation takes effect synchronously.
    public func matches(forCommittedQuery query: String, person: FacePersonID? = nil) -> PhotoSearchMatches? {
        guard resolvedQuery == query, resolvedPerson == person else { return nil }
        if let result {
            if result.person != nil, result.names?.valid == false { return Self.noPeopleMatches }
            return result.current
        }
        let isRetained = requestedQuery == query && requestedPerson == person && retainedPeople != nil
        return isRetained ? Self.noPeopleMatches : nil
    }

    public func personFilter(forCommittedQuery query: String, person: FacePersonID? = nil) -> MLPeopleQueryFilter? {
        if resolvedQuery == query, resolvedPerson == person, let filter = result?.person {
            if result?.names?.valid == false { return .init(terms: filter.terms, photos: []) }
            return filter
        }
        if requestedQuery == query, requestedPerson == person, let retainedPeople {
            return .init(terms: retainedPeople.terms, photos: [])
        }
        return person.map { _ in .init(terms: query, photos: []) }
    }

    /// True while `query` itself is still being resolved, so a host keeps its grid on the last result.
    public func isResolving(committedQuery query: String, person: FacePersonID? = nil) -> Bool {
        requestedQuery == query && requestedPerson == person && isSearching
    }

    public func setScope(_ scope: MLSearchScope) {
        guard scope != self.scope else { return }
        self.scope = scope
        if let requestedQuery { schedule(query: requestedQuery, person: requestedPerson) }
    }

    public func clear() {
        retainedPeople = nil
        pendingTask?.cancel()
        querySequence &+= 1
        result = nil
        isSearching = false
        requestedQuery = nil
        resolvedQuery = nil
    }
}

/// The lifecycle invalidates all names from the previous library or edit in the same actor turn.
@Observable public final class MLNameRevision: @unchecked Sendable {
    private let lock = NSLock()
    @ObservationIgnored private var current = true
    public var valid: Bool {
        access(keyPath: \.valid)
        return lock.withLock { current }
    }

    func invalidate() {
        withMutation(keyPath: \.valid) { lock.withLock { current = false } }
    }
}

struct MLPeopleQueryIdentity: Sendable {
    let terms: String
    let people: Set<FacePersonID>
}

/// Search terms after an optional name plus the photos permitted by the person filter.
public struct MLPeopleQueryFilter: Sendable {
    public let terms: String
    public let photos: Set<PhotoUID>
}

struct MLQueryMatches: Sendable {
    let matches: PhotoSearchMatches
    let names: MLNameRevision?
    let person: MLPeopleQueryFilter?

    init(matches: PhotoSearchMatches, names: MLNameRevision?, person: MLPeopleQueryFilter? = nil) {
        self.matches = matches
        self.names = names
        self.person = person
    }

    var current: PhotoSearchMatches? {
        if names?.valid == false { return person == nil ? matches.ordinary : nil }
        return matches
    }
}
