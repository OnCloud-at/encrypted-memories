import PhotosCore
import Testing

@testable import TimelineCore

@Suite struct TimelineCacheValidationPolicyTests {
    @Test func matchingStableTokenValidatesCachedInventory() async {
        let repository = CacheValidationRepository(currentToken: "event-4")

        #expect(
            await TimelineCacheValidationPolicy.validate(
                snapshot: snapshot(token: "event-4"), repository: repository
            ) == .validated(token: "event-4"))
        #expect(await repository.probeCount == 1)
    }

    @Test func changedTokenRequiresRefreshAndPreservesOldBaseline() async {
        let repository = CacheValidationRepository(currentToken: "event-5")

        #expect(
            await TimelineCacheValidationPolicy.validate(
                snapshot: snapshot(token: "event-4"), repository: repository
            ) == .refreshRequired(monitorBaseline: "event-5"))
    }

    @Test func missingPersistedTokenFailsClosedButStillCapturesMonitorBaseline() async {
        let repository = CacheValidationRepository(currentToken: "event-5")

        #expect(
            await TimelineCacheValidationPolicy.validate(
                snapshot: snapshot(token: nil), repository: repository
            ) == .refreshRequired(monitorBaseline: "event-5"))
        #expect(await repository.probeCount == 1)
    }

    /// A library saved before the v3 envelope keeps its cursor, but its token never equals the current one: the launch
    /// lists the library once, and the change monitor starts from the current token instead of the saved one.
    @Test func aV2SavedTokenRequiresOneRefreshAndSeedsTheMonitorWithTheCurrentToken() async {
        let repository = CacheValidationRepository(currentToken: InventoryValidationEnvelope.token(for: "event-4"))

        #expect(
            await TimelineCacheValidationPolicy.validate(
                snapshot: snapshot(token: "photos-inventory-v2:event-4"), repository: repository
            ) == .refreshRequired(monitorBaseline: InventoryValidationEnvelope.token(for: "event-4")))
    }

    @Test func failedProbeFailsClosed() async {
        let repository = CacheValidationRepository(currentToken: nil)

        #expect(
            await TimelineCacheValidationPolicy.validate(
                snapshot: snapshot(token: "event-4"), repository: repository
            ) == .refreshRequired(monitorBaseline: "event-4"))
    }

    @Test func terminalProbePreservesRecoveryMeaning() async {
        #expect(
            await TimelineCacheValidationPolicy.validate(
                snapshot: snapshot(token: "event-4"),
                repository: TerminalCacheValidationRepository()
            ) == .terminalFailure
        )
    }

    @Test(arguments: ["missing", "changed", "unpaired"])
    func publicationValidationRejectsAnUnprovenReread(state: String) async {
        let repository = RereadValidationRepository(state: state)
        let result = await TimelineCacheValidationPolicy.validateForPublication(
            snapshot: snapshot(token: InventoryValidationEnvelope.token(for: "a")), repository: repository)
        #expect(result.validation == .refreshRequired(monitorBaseline: ""))
        #expect(result.snapshot == nil, "An unproven reread cannot become an authoritative publication")
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationDuringRereadCannotValidateAPublication() async {
        let repository = RereadValidationRepository(state: "held")
        let validation = Task {
            await TimelineCacheValidationPolicy.validateForPublication(
                snapshot: snapshot(token: InventoryValidationEnvelope.token(for: "a")), repository: repository)
        }
        await repository.waitUntilHeld()
        validation.cancel()
        await repository.release()
        let result = await validation.value
        #expect(result.validation == .refreshRequired(monitorBaseline: ""))
        #expect(result.snapshot == nil)
    }

    @Test
    func failedCheapValidationCannotAuthorizeACacheReread() async {
        let repository = FailedRereadValidationRepository()
        let result = await TimelineCacheValidationPolicy.validateForPublication(
            snapshot: snapshot(token: InventoryValidationEnvelope.token(for: "a")), repository: repository)
        #expect(result.validation == .refreshRequired(monitorBaseline: InventoryValidationEnvelope.token(for: "b")))
        #expect(result.snapshot == nil, "A failed cheap check must not authorize cached content for publication")
        #expect(await repository.cachedReads == 0, "A failed cheap check proceeds directly to authoritative recovery")
    }

    private func snapshot(token: String?) -> CachedTimelineSnapshot {
        CachedTimelineSnapshot(sections: [], validationToken: token)
    }
}

private actor CacheValidationRepository: PhotosRepository, LibraryChangeTokenProvider {
    let currentToken: String?
    private(set) var probeCount = 0

    init(currentToken: String?) {
        self.currentToken = currentToken
    }

    func loadTimeline() async throws -> [TimelineSection] { [] }

    func libraryChangeToken() async throws -> String {
        probeCount += 1
        guard let currentToken else { throw ProbeFailure() }
        return currentToken
    }
}

private struct ProbeFailure: Error {}

private struct TerminalCacheValidationRepository: PhotosRepository, LibraryChangeTokenProvider {
    func loadTimeline() async throws -> [TimelineSection] { [] }

    func libraryChangeToken() async throws -> String {
        throw TerminalCacheValidationError()
    }
}

private struct TerminalCacheValidationError: LibraryChangeTerminalError {}

private actor RereadValidationRepository: PhotosRepository, LibraryChangeTokenProvider {
    let state: String
    private var held = false
    private var continuation: CheckedContinuation<Void, Never>?
    init(state: String) { self.state = state }
    func loadTimeline() async throws -> [TimelineSection] { [] }
    func launchValidationToken(for snapshot: CachedTimelineSnapshot) async throws -> String {
        InventoryValidationEnvelope.token(for: "a")
    }
    func libraryChangeToken() async throws -> String { "a#media=1#order=1" }
    func cachedTimelineSnapshot() async -> CachedTimelineSnapshot? {
        if state == "held" {
            held = true
            await withCheckedContinuation { continuation = $0 }
        }
        if state == "missing" { return nil }
        return CachedTimelineSnapshot(
            sections: [],
            validationToken: state == "changed"
                ? InventoryValidationEnvelope.token(for: "b")
                : state == "unpaired" ? nil : InventoryValidationEnvelope.token(for: "a"))
    }
    func waitUntilHeld() async { while !held { await Task.yield() } }
    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private actor FailedRereadValidationRepository: PhotosRepository, LibraryChangeTokenProvider {
    private(set) var cachedReads = 0
    func loadTimeline() async throws -> [TimelineSection] { [] }
    func launchValidationToken(for snapshot: CachedTimelineSnapshot) async throws -> String {
        InventoryValidationEnvelope.token(for: "b")
    }
    func libraryChangeToken() async throws -> String { "b#media=1#order=1" }
    func cachedTimelineSnapshot() async -> CachedTimelineSnapshot? {
        cachedReads += 1
        return CachedTimelineSnapshot(sections: [], validationToken: InventoryValidationEnvelope.token(for: "a"))
    }
}
