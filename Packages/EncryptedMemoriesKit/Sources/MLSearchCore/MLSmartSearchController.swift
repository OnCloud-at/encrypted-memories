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
    public var allowsPeople: Bool { snapshot.peopleSession != nil && !faceSwitch.pending }
    package var portraitAccess: MLNameRevision? { allowsPeople ? snapshot.faceAccess?.presentation : nil }
    private var faceSwitch = MLSmartSearchStartSwitch()
    public var faceRecognitionEnabled: Bool { faceSwitch.value(snapshot.faceRecognitionEnabled) }
    /// Identifies a new answer across controllers. A repeated pause with the same stored results needs no reread.
    @ObservationIgnored public private(set) var snapshotRevision: UInt64 = 0
    private static var lastRevision: UInt64 = 0
    public private(set) var presentation = MLSmartSearchPresentation(snapshot: .disabled)
    public private(set) var modelPresentation = MLSmartSearchModelPresentation(snapshot: .disabled)
    public private(set) var availableSearchScopes: [MLSearchScope] = [.all]
    /// The switch between a tap and the lifecycle's answer; it shows the tap at once and never an older state.
    public private(set) var startSwitch = MLSmartSearchStartSwitch()
    package private(set) var needsBackgroundWindow = true

    @ObservationIgnored private let lifecycle: MLSmartSearchLifecycle
    @ObservationIgnored private let artifactAccess: MLScopedArtifactAccess
    @ObservationIgnored private var observationTask: Task<Void, Never>?

    public init(
        lifecycle: MLSmartSearchLifecycle, artifactAccess: MLScopedArtifactAccess = .securityScoped,
        backgroundScheduler: BackgroundWorkScheduler? = nil
    ) {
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
                if let backgroundScheduler {
                    let needsWindow = await lifecycle.restoredEnablement != false
                    if self.needsBackgroundWindow != needsWindow {
                        self.needsBackgroundWindow = needsWindow
                        backgroundScheduler.requestWindows()
                    }
                }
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
        guard snapshot.faceIntent >= self.snapshot.faceIntent else { return }
        startSwitch.apply(snapshot)
        faceSwitch.apply(intent: snapshot.faceIntent)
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

    public func setFaceRecognition(_ enabled: Bool) {
        let intent = faceSwitch.request(on: enabled)
        Task { [lifecycle] in await lifecycle.setFaceRecognition(enabled, intent: intent) }
    }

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

extension MLSmartSearchController: SimilarPhotoSearching {
    public var visualSession: UInt64? { snapshot.visualSession }
    public var isVisualIndexComplete: Bool { snapshot.isVisualIndexComplete }

    /// The photos of `library` that look like `uid`, most similar first. Empty while Smart Search is off or its index
    /// cannot answer.
    public func similarPhotoUIDs(to uid: PhotoUID, in library: TimelineSnapshot) async -> [PhotoUID] {
        (try? await lifecycle.similarPhotoUIDs(to: uid, in: library)) ?? []
    }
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
            resolvedPerson = nil
            return
        }

        requestedQuery = trimmed
        isSearching = true
        let scope = self.scope
        pendingTask = Task { [weak self, lifecycle, debounce, maximumCandidateResults] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            if let person {
                guard let changes = await lifecycle.peopleChanges() else {
                    self?.publish(nil, query: trimmed, person: person, sequence: sequence)
                    return
                }
                for await _ in changes {
                    guard await self?.resolvePick(person, words: trimmed, scope: scope, sequence: sequence) == false
                    else { return }
                }
            } else {
                let matches = try? await lifecycle.queryMatches(trimmed, scope: scope, limit: maximumCandidateResults)
                self?.publish(matches, query: trimmed, person: nil, sequence: sequence)
            }
        }
    }

    /// Keep a resolved person attached to the current membership while the search stays open.
    private func resolvePick(
        _ person: FacePersonID, words: String, scope: MLSearchScope, sequence: UInt64
    ) async -> Bool {
        guard !Task.isCancelled, sequence == querySequence else { return true }
        let previous = resolvedPerson == person ? result : nil
        if let filter = previous?.person {
            if filter.isRevoked {
                if isSearching { publish(nil, query: words, person: person, sequence: sequence) }
                return true
            }
            if !isSearching, filter.isCurrent { return false }
        }
        do {
            let matches = try await lifecycle.pickedPersonMatches(
                person, words: words, scope: scope, limit: maximumCandidateResults,
                ordinary: isSearching ? nil : previous?.matches.ordinary, retaining: previous?.person)
            publish(matches, query: words, person: person, sequence: sequence)
            return matches == nil
        } catch is MLPeopleMembershipPending {
            return false
        } catch {
            publish(nil, query: words, person: person, sequence: sequence)
            return true
        }
    }

    private func publish(_ matches: MLQueryMatches?, query: String, person: FacePersonID?, sequence: UInt64) {
        guard !Task.isCancelled, sequence == querySequence else { return }
        result = matches
        observeNames(for: query, matches: matches)
        resolvedQuery = query
        resolvedPerson = person
        isSearching = false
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
        guard scope == .all, requestedQuery == text, let result, result.names === previous else { return }
        let refreshed = try? await lifecycle.nameMatches(for: text, ordinary: result.matches.ordinary)
        guard scope == .all, requestedQuery == text, self.result?.names === previous else { return }
        self.result = refreshed ?? MLQueryMatches(matches: result.matches.ordinary, names: nil)
        observeNames(for: text, matches: self.result)
    }

    /// A committed query keeps its result while the next query resolves. Revocation takes effect synchronously.
    public func matches(forCommittedQuery query: String, person: FacePersonID? = nil) -> PhotoSearchMatches? {
        guard resolvedPerson == person, person != nil || resolvedQuery == query,
            result?.person?.isRevoked != true
        else { return nil }
        return result?.current
    }

    public func isMissingPickedPerson(_ person: FacePersonID?) -> Bool {
        person != nil && resolvedPerson == person && (result == nil || result?.person?.isRevoked == true)
    }

    public func personFilter(for person: FacePersonID?) -> MLPeopleQueryFilter? {
        guard let person, resolvedPerson == person, let filter = result?.person, !filter.isRevoked else { return nil }
        return filter
    }

    /// True while `query` itself is still being resolved, so a host keeps its grid on the last result.
    public func isResolving(committedQuery query: String, person: FacePersonID? = nil) -> Bool {
        requestedQuery == query && requestedPerson == person && isSearching
    }

    public static func isProjectionPending(
        _ coordinator: MLSmartSearchQueryCoordinator?, query: String, person: FacePersonID?,
        hasCommittedSuggestion: Bool
    ) -> Bool {
        if person != nil, coordinator?.personFilter(for: person)?.isCurrent != true { return true }
        return !hasCommittedSuggestion && coordinator?.isResolving(committedQuery: query, person: person) == true
    }

    public func setScope(_ scope: MLSearchScope) {
        guard scope != self.scope else { return }
        self.scope = scope
        if let requestedQuery { update(query: requestedQuery, person: requestedPerson) }
    }

    public func clear() {
        pendingTask?.cancel()
        querySequence &+= 1
        result = nil
        isSearching = false
        requestedQuery = nil
        requestedPerson = nil
        resolvedQuery = nil
        resolvedPerson = nil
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

struct MLPeopleMembershipPending: Error {}

public struct MLPeopleQueryFilter: Sendable {
    public let terms: String
    private let membership: PeopleRead<PersonPhotos>

    var isRevoked: Bool { membership.isRevoked }
    var isCurrent: Bool { membership.current != nil }
    public var photos: Set<PhotoUID> { membership.current?.photos ?? [] }

    func permitsRetaining(_ person: FacePersonID) -> Bool {
        membership.presented?.person?.id == person
    }

    init(terms: String, membership: PeopleRead<PersonPhotos>) {
        self.terms = terms
        self.membership = membership
    }
}

struct MLQueryMatches: Sendable {
    let matches: PhotoSearchMatches
    let names: MLNameRevision?
    var person: MLPeopleQueryFilter? = nil
    var current: PhotoSearchMatches { names?.valid == false ? matches.ordinary : matches }
}
