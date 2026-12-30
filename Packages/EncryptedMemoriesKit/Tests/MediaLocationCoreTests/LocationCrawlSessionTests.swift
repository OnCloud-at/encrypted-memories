import CryptoKit
import Foundation
import PhotosCore
import Testing

@testable import MediaLocationCore

@Suite @MainActor struct LocationCrawlSessionTests {
    @Test func aStartedCrawlProbesOnlyOnceUntilItIsPausedOrRestarted() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let session = fixture.session()
        session.updateInventory(fixture.items)

        session.start(items: fixture.items, fixture.start())
        let first = session.startingTask
        session.start(items: fixture.items, fixture.start())
        #expect(session.startingTask == first, "a repeated start keeps the running start")
        try await waitUntil { session.index.scanProgress.phase == .completed }

        #expect(session.crawlStartsForTesting == 1)
        #expect(fixture.probes.value() == fixture.items.count, "a repeated start does not crawl twice")
        #expect(session.isStarted)
    }

    @Test(.timeLimit(.minutes(1)))
    func aCrawlWaitsWhileTheDeviceIsCriticallyHotAndResumesAtOnceWhenItCoolsDown() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let state = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .critical))
        // A wait of one hour: only the change of the device state can end it.
        let session = fixture.session(
            crawl: LocationCrawl(throttle: .zero, backoff: .seconds(3600)), runtimeState: state)
        session.updateInventory(fixture.items)
        let (lines, sink) = AsyncStream<String>.makeStream()

        session.start(items: fixture.items, fixture.start(log: { sink.yield($0) }))
        // The crawl logs once when it waits, and once when it ends; the first of the two decides.
        var verdict = ""
        for await line in lines where ["backing off", "completed", "FAILED"].contains(where: line.contains) {
            verdict = line
            break
        }
        #expect(verdict.contains("backing off"))
        #expect(fixture.probes.value() == 0)

        state.update { $0.thermalLevel = .nominal }
        for await line in lines where line.contains("completed") || line.contains("FAILED") {
            verdict = line
            break
        }
        #expect(verdict.contains("completed"))
        #expect(fixture.probes.value() == fixture.items.count)
        session.pause()
    }

    #if DEBUG
        @Test(.timeLimit(.minutes(1)))
        func cancellingWindowWaitsLeavesOneRunningCrawlWithNoWaiters() async throws {
            let fixture = Fixture()
            defer { fixture.remove() }
            let crawl = LocationCrawl(throttle: .zero)
            let session = fixture.session(crawl: crawl)
            let (entered, signal) = AsyncStream<Void>.makeStream()
            let (held, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            var start = fixture.start()
            start.location = .init { _ in
                signal.yield()
                for await _ in held {}
                return .noLocation
            }
            session.start(items: fixture.items, start)
            var probe = entered.makeAsyncIterator()
            try #require(await probe.next() != nil)

            for _ in 0..<3 {
                let window = Task { await session.scanEnded() }
                while await crawl.runWaiterCount == 0, !Task.isCancelled { await Task.yield() }
                window.cancel()
                await window.value
                #expect(await crawl.runWaiterCount == 0)
                #expect(session.isStarted)
            }
            release.finish()
            await session.scanEnded()
            #expect(session.isComplete)
        }

        @Test(.timeLimit(.minutes(1)), arguments: [false, true])
        func aSessionDefersInventoryPreparationAtCriticalHeat(afterPublication: Bool) async throws {
            let fixture = Fixture()
            defer { fixture.remove() }
            let state = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .critical))
            let session = fixture.session(
                headStart: .zero, crawl: LocationCrawl(throttle: .zero), runtimeState: state)
            if afterPublication { session.updateInventory(fixture.items) }
            let builds = Counter()
            session.beforeInventoryBuildForTesting = { _ = builds.increment() }
            let (lines, sink) = AsyncStream<String>.makeStream()
            var progress = lines.makeAsyncIterator()
            session.start(items: fixture.items, fixture.start(log: { sink.yield($0) }))
            while let line = await progress.next(), !line.contains("backing off") {
                try #require(!line.contains("completed") && !line.contains("FAILED"))
            }
            #expect(builds.value() == 0)
            #expect(session.crawlStartsForTesting == 0)
            state.update { $0.thermalLevel = .nominal }
            while let line = await progress.next(), !line.contains("completed") {
                try #require(!line.contains("FAILED"))
            }
            #expect(builds.value() == 1)
            #expect(fixture.probes.value() == fixture.items.count)
            session.pause()
            await session.stoppingTask?.value
        }

        @Test(.timeLimit(.minutes(1)))
        func anInventoryBuildInterruptedByHeatDoesNotReturnAProjection() async throws {
            let fixture = Fixture()
            defer { fixture.remove() }
            let state = LibraryRuntimeState()
            let session = fixture.session(headStart: .zero, runtimeState: state)
            let builds = Counter()
            let reads = Counter()
            session.beforeInventoryBuildForTesting = {
                if builds.increment() == 1 { state.update { $0.thermalLevel = .critical } }
            }
            session.afterInventoryReadForTesting = { _ = reads.increment() }
            let (lines, sink) = AsyncStream<String>.makeStream()
            var progress = lines.makeAsyncIterator()
            session.start(items: fixture.items, fixture.start(log: { sink.yield($0) }))
            while let line = await progress.next(), !line.contains("backing off") {
                try #require(!line.contains("completed") && !line.contains("FAILED"))
            }
            #expect(reads.value() == 0)
            state.update { $0.thermalLevel = .nominal }
            while let line = await progress.next(), !line.contains("completed") {
                try #require(!line.contains("FAILED"))
            }
            #expect(builds.value() == 2)
            #expect(fixture.probes.value() == fixture.items.count)
            session.pause()
            await session.stoppingTask?.value
        }

        @Test(.timeLimit(.minutes(1)))
        func aSessionRechecksHeatAfterTheInventoryRead() async throws {
            let fixture = Fixture()
            defer { fixture.remove() }
            let state = LibraryRuntimeState()
            let session = fixture.session(headStart: .zero, runtimeState: state)
            let reads = Counter()
            session.afterInventoryReadForTesting = {
                if reads.increment() == 1 { state.update { $0.thermalLevel = .critical } }
            }
            let (lines, sink) = AsyncStream<String>.makeStream()
            var progress = lines.makeAsyncIterator()
            session.start(items: fixture.items, fixture.start(log: { sink.yield($0) }))
            while let line = await progress.next(), !line.contains("backing off") {
                try #require(!line.contains("completed") && !line.contains("FAILED"))
            }
            #expect(reads.value() == 1)
            #expect(session.crawlStartsForTesting == 0)
            #expect(fixture.probes.value() == 0)
            state.update { $0.thermalLevel = .nominal }
            while let line = await progress.next(), !line.contains("completed") {
                try #require(!line.contains("FAILED"))
            }
            #expect(fixture.probes.value() == fixture.items.count)
            session.pause()
            await session.stoppingTask?.value
        }
    #endif

    @Test(.timeLimit(.minutes(1)))
    func aCrawlKeepsGoingAtSeriousHeat() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let state = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .serious))
        let pauses = PauseLog()
        let session = fixture.session(
            crawl: LocationCrawl(throttle: .milliseconds(10), sleep: { pauses.record($0) }), runtimeState: state)
        session.updateInventory(fixture.items)
        let (lines, sink) = AsyncStream<String>.makeStream()

        session.start(items: fixture.items, fixture.start(log: { sink.yield($0) }))
        var verdict = ""
        for await line in lines where ["backing off", "completed", "FAILED"].contains(where: line.contains) {
            verdict = line
            break
        }
        #expect(verdict.contains("completed"))
        #expect(fixture.probes.value() == fixture.items.count)
        #expect(
            pauses.values == Array(repeating: .milliseconds(50), count: fixture.items.count),
            "serious heat stretches each pause to five times 10 ms")
        session.pause()
    }

    @Test(.timeLimit(.minutes(1)))
    func aCrawlThatWaitsForHeatChecksLessOftenWhileItStaysHot() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let state = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .critical))
        let waits = PauseLog()
        let session = fixture.session(
            crawl: LocationCrawl(throttle: .zero, backoff: .milliseconds(500)), runtimeState: state,
            sleep: {
                waits.record($0)
                if waits.values.count == 5 { state.update { $0.thermalLevel = .nominal } }
            })
        session.updateInventory(fixture.items)
        let (lines, sink) = AsyncStream<String>.makeStream()

        session.start(items: fixture.items, fixture.start(log: { sink.yield($0) }))
        for await line in lines where line.contains("completed") || line.contains("FAILED") { break }

        #expect(waits.values == [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(4)])
        #expect(fixture.probes.value() == fixture.items.count)
        session.pause()
    }

    @Test(.timeLimit(.minutes(1)))
    func aCrawlThatWaitsForTheGridChecksAtTheBaseIntervalSoItContinuesAsBefore() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let waits = PauseLog()
        let session = fixture.session(
            crawl: LocationCrawl(throttle: .zero, backoff: .milliseconds(500)), sleep: { waits.record($0) })
        session.updateInventory(fixture.items)
        let (lines, sink) = AsyncStream<String>.makeStream()

        session.start(
            items: fixture.items,
            fixture.start(visibleDemand: { waits.values.count < 4 }, log: { sink.yield($0) }))
        for await line in lines where line.contains("completed") || line.contains("FAILED") { break }

        #expect(waits.values == Array(repeating: .milliseconds(500), count: 4))
        #expect(fixture.probes.value() == fixture.items.count)
        session.pause()
    }

    @Test func theHostsAccountCheckRejectsAStaleStart() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let session = fixture.session(headStart: .milliseconds(50))
        let current = Flag(true)

        session.start(items: fixture.items, fixture.start(isCurrent: { current.get() }))
        let starter = session.startingTask
        current.set(false)
        await starter?.value

        #expect(session.crawlStartsForTesting == 0, "the stale start never reached the crawl")
        #expect(fixture.probes.value() == 0)
    }

    @Test func aStoreSessionIsRequiredWhenThePlatformAsksForIt() async throws {
        let fixture = Fixture(configureStore: false)
        defer { fixture.remove() }
        let session = fixture.session(requiresStoreSession: true)

        session.start(items: fixture.items, fixture.start())
        await session.startingTask?.value
        #expect(session.crawlStartsForTesting == 0, "without the account's restored location cache no crawl starts")
        #expect(fixture.probes.value() == 0)

        fixture.store.configure(accountUID: "acct", key: SymmetricKey(size: .bits256))
        session.prepareRestart()
        session.start(items: fixture.items, fixture.start())
        try await waitUntil { session.index.scanProgress.phase == .completed }
        #expect(fixture.probes.value() == fixture.items.count)
    }

    @Test func aFinishedCrawlRestartsOnlyForANewerInventory() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let session = fixture.session()
        session.updateInventory(fixture.items)
        session.start(items: fixture.items, fixture.start())
        try await waitUntil { session.index.scanProgress.phase == .completed }
        #expect(!session.finishedWithOutdatedInventory, "the crawl read the newest inventory")

        session.updateInventory(fixture.items + [PhotoItem.fixture("d")])
        #expect(session.finishedWithOutdatedInventory)
    }

    @Test(.timeLimit(.minutes(1))) func aHeatBlockedStarterCanBeJoinedAfterTeardown() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .critical))
        let sleeps = Counter()
        let (entered, enteredSink) = AsyncStream<Void>.makeStream()
        let (resume, resumeSink) = AsyncStream<Void>.makeStream()
        let session = fixture.session(
            headStart: .zero, runtimeState: runtime,
            sleep: { _ in
                if sleeps.increment() == 1 {
                    enteredSink.yield(())
                    var iterator = resume.makeAsyncIterator()
                    _ = await iterator.next()
                } else {
                    runtime.update { $0.thermalLevel = .nominal }
                }
            })
        session.start(items: fixture.items, fixture.start())
        var waits = entered.makeAsyncIterator()
        _ = await waits.next()
        let starter = try #require(session.startingTask)

        session.resetForTeardown()
        resumeSink.finish()
        await starter.value

        #expect(runtime.snapshot().thermalLevel == .critical)
        #expect(sleeps.value() == 1)
        #expect(session.crawlStartsForTesting == 0)
    }

    @Test func aTeardownResetKeepsTheStartTaskForTheJoin() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let session = fixture.session(headStart: .milliseconds(50))
        let current = Flag(true)
        session.updateInventory(fixture.items)
        session.start(items: fixture.items, fixture.start(isCurrent: { current.get() }))
        let starter = session.startingTask

        current.set(false)
        session.resetForTeardown()

        #expect(!session.isStarted)
        #expect(session.startingTask != nil, "the teardown joins the start task")
        await starter?.value
        #expect(session.crawlStartsForTesting == 0, "the host's account check rejects the start")
        #expect(fixture.probes.value() == 0)
    }
}

@MainActor
private struct Fixture {
    let directory: URL
    let store: PhotoLocationStore
    let probes = Counter()
    let items = ["a", "b", "c"].map(PhotoItem.fixture)

    init(configureStore: Bool = true) {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("crawl-session-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = PhotoLocationStore(directory: directory)
        if configureStore { store.configure(accountUID: "acct", key: SymmetricKey(size: .bits256)) }
    }

    func session(
        headStart: Duration = .milliseconds(1), requiresStoreSession: Bool = false,
        crawl: LocationCrawl = LocationCrawl(throttle: .zero),
        runtimeState: LibraryRuntimeState = LibraryRuntimeState(),
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) -> LocationCrawlSession {
        LocationCrawlSession(
            platform: .init(headStart: headStart, requiresStoreSession: requiresStoreSession),
            index: PhotoLocationIndex(),
            store: store,
            crawl: crawl,
            isEnabled: { true },
            runtimeState: runtimeState,
            sleep: sleep
        )
    }

    func start(
        visibleDemand: @escaping @Sendable () async -> Bool = { false },
        isCurrent: @escaping @MainActor () -> Bool = { true },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) -> LocationCrawlSession.Start {
        let probes = probes
        return LocationCrawlSession.Start(
            accountUID: "acct",
            location: .init { _ in
                _ = probes.increment()
                return .found(latitude: 47.8, longitude: 13.0)
            },
            visibleDemand: visibleDemand,
            log: log,
            isCurrent: isCurrent
        )
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
    func value() -> Int { lock.withLock { count } }
}

@MainActor private final class Flag {
    private var value: Bool
    init(_ value: Bool) { self.value = value }
    func set(_ value: Bool) { self.value = value }
    func get() -> Bool { value }
}

extension PhotoItem {
    fileprivate static func fixture(_ id: String) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: id), captureTime: Date(timeIntervalSince1970: 1_700_000_000),
            mediaType: "image/jpeg")
    }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("condition not met within \(timeout)")
}

/// The pauses between two photos, recorded instead of slept.
private final class PauseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Duration] = []
    var values: [Duration] { lock.withLock { recorded } }
    func record(_ value: Duration) { lock.withLock { recorded.append(value) } }
}
