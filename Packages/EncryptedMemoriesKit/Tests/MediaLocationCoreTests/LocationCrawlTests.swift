import CryptoKit
import Foundation
import PhotosCore
import Testing

@testable import MediaLocationCore

@Test(.timeLimit(.minutes(1)))
@MainActor func crawlOnlyReadsInventoryWhenTheDeviceCanWork() async {
    let directory = tempDir()
    defer { try? FileManager.default.removeItem(at: directory) }
    let index = PhotoLocationIndex()
    let crawl = LocationCrawl(throttle: .zero, saveEvery: 1, sleep: { _ in })
    let hot = Flag()
    hot.set(true)
    let (messages, log) = AsyncStream<String>.makeStream()
    await crawl.start(
        uids: [], captureDates: [:],
        location: { _ in
            hot.set(true)
            return .noLocation
        },
        index: index, store: makeStore(directory),
        shouldYield: { hot.get() },
        waitWhileYielding: { _ in hot.set(false) },
        log: { log.yield($0) },
        inventory: {
            #expect(!hot.get(), "inventory preparation and refresh wait for the device to cool")
            return LocationCrawlInventory(uids: [uid("photo")])
        })
    for await message in messages where message.contains("completed") || message.contains("FAILED") { break }
    #expect(index.scanProgress.scanned == 1)
    await crawl.cancel()
}

private func uid(_ n: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: n) }
private func tempDir() -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("crawltest-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}
private func makeStore(_ dir: URL) -> PhotoLocationStore {
    let store = PhotoLocationStore(directory: dir)
    store.configure(accountUID: "acct", key: SymmetricKey(size: .bits256))
    return store
}

/// Thread-safe flag/counter boxes for the `@Sendable` probe closures.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ v: Bool) { lock.withLock { value = v } }
    func get() -> Bool { lock.withLock { value } }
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

private actor CrawlLatch {
    private var released = false
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func hasEntered() -> Bool { entered }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func wait() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor WaitLog {
    private(set) var values: [Duration] = []
    func record(_ value: Duration) { values.append(value) }
}

/// Answers the yield question from a script and says "go on" when the script ends.
private final class YieldScript: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Bool]
    init(_ answers: [Bool]) { self.answers = answers }
    func next() -> Bool { lock.withLock { answers.isEmpty ? false : answers.removeFirst() } }
}

private actor CompletionLatch {
    private var completed = false

    func markCompleted() { completed = true }
    func isCompleted() -> Bool { completed }
}

private func yieldToScheduledWork() async {
    for _ in 0..<20 { await Task.yield() }
}

private func waitUntil(timeout: Duration = .seconds(5), _ condition: @MainActor @Sendable () async -> Bool) async throws
{
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("condition not met within \(timeout)")
}

@Suite struct LocationCrawlTests {
    @Test func cancelAwaitsAnInFlightProbe() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let crawl = LocationCrawl(throttle: .zero)
        let probeGate = CrawlLatch()
        let cancellationFinished = CompletionLatch()

        await crawl.start(
            uids: [uid("blocked")],
            captureDates: [:],
            location: { _ in
                await probeGate.wait()
                return .found(latitude: 47.8, longitude: 13.0)
            },
            index: index,
            store: store
        )
        await probeGate.waitUntilEntered()

        let cancellation = Task {
            await crawl.cancel()
            await cancellationFinished.markCompleted()
        }
        await yieldToScheduledWork()
        let finishedBeforeRelease = await cancellationFinished.isCompleted()
        #expect(!finishedBeforeRelease, "cancel must join an in-flight provider call")

        await probeGate.release()
        await cancellation.value
        #expect(await cancellationFinished.isCompleted())
    }

    @Test func restartingCrawlJoinsThePreviousGeneration() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let crawl = LocationCrawl(throttle: .zero)
        let firstGate = CrawlLatch()
        let secondGate = CrawlLatch()
        let (cancellationEvents, cancellationSignal) = AsyncStream<Void>.makeStream()
        defer { cancellationSignal.finish() }
        let first = uid("first")
        let second = uid("second")

        await crawl.start(
            uids: [first],
            captureDates: [:],
            location: { _ in
                await withTaskCancellationHandler {
                    await firstGate.wait()
                    return .found(latitude: 47.0, longitude: 13.0)
                } onCancel: {
                    cancellationSignal.yield(())
                }
            },
            index: index,
            store: store
        )
        await firstGate.waitUntilEntered()

        let restart = Task {
            await crawl.start(
                uids: [second],
                captureDates: [:],
                location: { _ in
                    await secondGate.wait()
                    return .found(latitude: 48.0, longitude: 14.0)
                },
                index: index,
                store: store
            )
        }
        let cancellationObserved = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in cancellationEvents { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(30))
                return false
            }
            let observed = await group.next() ?? false
            group.cancelAll()
            return observed
        }
        guard cancellationObserved else {
            Issue.record("The old crawl did not receive cancellation within 30 seconds")
            await firstGate.release()
            await secondGate.release()
            await restart.value
            return
        }
        let secondEnteredBeforeRelease = await secondGate.hasEntered()
        #expect(!secondEnteredBeforeRelease, "a replacement crawl must wait for the old generation")

        await firstGate.release()
        await restart.value
        await secondGate.waitUntilEntered()
        await secondGate.release()
        try await waitUntil { await index.scanProgress.phase == .completed }

        let coordinates = await index.coordinates
        #expect(coordinates.map(\.uid) == [second], "a canceled generation must not publish coordinates")
    }

    @Test func concurrentReplacementStartsCoalesceToNewestGeneration() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let crawl = LocationCrawl(throttle: .zero)
        let oldProbeGate = CrawlLatch()
        let firstRequestReady = CompletionLatch()
        let old = uid("old")
        let first = uid("first-replacement")
        let newest = uid("newest-replacement")

        await crawl.start(
            uids: [old],
            captureDates: [:],
            location: { _ in
                await oldProbeGate.wait()
                return .found(latitude: 47.0, longitude: 13.0)
            },
            index: index,
            store: store
        )
        await oldProbeGate.waitUntilEntered()

        let firstReplacement = Task {
            await firstRequestReady.markCompleted()
            await crawl.start(
                uids: [first],
                captureDates: [:],
                location: { _ in .found(latitude: 48.0, longitude: 14.0) },
                index: index,
                store: store
            )
        }
        try await waitUntil { await firstRequestReady.isCompleted() }
        await yieldToScheduledWork()

        let newestReplacement = Task {
            await crawl.start(
                uids: [newest],
                captureDates: [:],
                location: { _ in .found(latitude: 49.0, longitude: 15.0) },
                index: index,
                store: store
            )
        }
        await yieldToScheduledWork()
        let coordinatesBeforeRelease = await index.coordinates
        #expect(
            !coordinatesBeforeRelease.contains { $0.uid == first },
            "the first replacement must wait for the old probe")
        #expect(
            !coordinatesBeforeRelease.contains { $0.uid == newest },
            "the newest replacement must wait for the old probe")

        await oldProbeGate.release()
        await firstReplacement.value
        await newestReplacement.value
        try await waitUntil { await index.scanProgress.phase == .completed }

        let coordinates = await index.coordinates
        #expect(coordinates.map(\.uid) == [newest], "only the newest replacement may publish")
    }

    @Test func canceledAccountACrawlCannotWriteAccountBState() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let crawl = LocationCrawl(throttle: .zero)
        let probeGate = CrawlLatch()
        let probeReturned = CompletionLatch()
        let accountBKey = SymmetricKey(size: .bits256)

        await crawl.start(
            uids: [uid("account-a")],
            captureDates: [:],
            location: { _ in
                await probeGate.wait()
                await probeReturned.markCompleted()
                return .found(latitude: 47.0, longitude: 13.0)
            },
            index: index,
            store: store
        )
        await probeGate.waitUntilEntered()

        let cancellation = Task { await crawl.cancel() }
        await yieldToScheduledWork()
        store.configure(accountUID: "account-b", key: accountBKey)
        await index.replaceAll([])
        await probeGate.release()
        await cancellation.value
        await yieldToScheduledWork()

        #expect(await probeReturned.isCompleted())
        #expect(await index.coordinates.isEmpty, "account A must not merge into account B's index")
        #expect(store.load().isEmpty, "account A must not persist through account B's configured store")
    }

    @Test func theWaitWhileYieldingGrowsForOnePhotoAndStartsAtTheBaseAgainForTheNext() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let waits = WaitLog()
        let script = YieldScript([true, true, true, false, true, true, false])
        let crawl = LocationCrawl(throttle: .zero, backoff: .seconds(1))
        let (lines, sink) = AsyncStream<String>.makeStream()

        await crawl.start(
            uids: [uid("a"), uid("b"), uid("c")], captureDates: [:], location: { _ in .noLocation },
            index: index, store: store, shouldYield: { script.next() }, stateCanEndTheWait: { true },
            waitWhileYielding: { await waits.record($0) }, log: { sink.yield($0) })
        for await line in lines where line.contains("completed") || line.contains("FAILED") { break }

        #expect(await waits.values == [.seconds(1), .seconds(2), .seconds(4), .seconds(1), .seconds(2)])
    }

    @Test func aWaitThatTheDeviceStateCannotEndStaysAtTheBaseInterval() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let waits = WaitLog()
        let script = YieldScript([true, true, true, false])
        let crawl = LocationCrawl(throttle: .zero, backoff: .seconds(1))
        let (lines, sink) = AsyncStream<String>.makeStream()

        await crawl.start(
            uids: [uid("a")], captureDates: [:], location: { _ in .noLocation },
            index: index, store: store, shouldYield: { script.next() },
            waitWhileYielding: { await waits.record($0) }, log: { sink.yield($0) })
        for await line in lines where line.contains("completed") || line.contains("FAILED") { break }

        #expect(await waits.values == [.seconds(1), .seconds(1), .seconds(1)])
    }

    @Test(.timeLimit(.minutes(1)))
    func aLocationPageYieldsBeforeDeliveryAndStopsWithTheCrawl() async {
        let directory = tempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let index = await PhotoLocationIndex()
        let visible = Flag()
        let (decisions, decision) = AsyncStream<Bool>.makeStream()
        let crawl = LocationCrawl(saveEvery: 2, sleep: { _ in decision.yield(false) })
        let ids = [uid("a"), uid("b"), uid("c")]
        await crawl.start(
            uids: ids, captureDates: [:], location: { _ in .noLocation }, index: index, store: store,
            shouldYield: { visible.get() },
            waitWhileYielding: { _ in
                decision.yield(true)
                throw CancellationError()
            },
            page: { page in
                #expect(page == Array(ids.prefix(2)))
                visible.set(true)
                return (ArraySlice(page.map { _ in PhotoMetadata() }), { true })
            }, runtimeState: LibraryRuntimeState())
        #expect(await decisions.first { _ in true } == true)
        await crawl.cancel()
        #expect(await index.indexedUIDs().isEmpty)
        #expect(store.loadSnapshot().noLocationUIDs.isEmpty)
    }

    @Test(arguments: [
        LibraryRuntimeSnapshot(thermalLevel: .serious), LibraryRuntimeSnapshot(memoryPressure: .warning),
        LibraryRuntimeSnapshot(memoryHeadroom: .critical),
        LibraryRuntimeSnapshot(executionOpportunity: .backgroundPermitted),
    ])
    func constrainedScansReadOnePhotoAtATime(_ state: LibraryRuntimeSnapshot) async {
        let directory = tempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let index = await PhotoLocationIndex()
        let crawl = LocationCrawl(sleep: { _ in })
        let (lines, sink) = AsyncStream<String>.makeStream()
        let ids = [uid("a"), uid("b")]
        await crawl.start(
            uids: ids, captureDates: [:], location: { _ in .noLocation }, index: index, store: store,
            log: { sink.yield($0) },
            page: { _ in
                Issue.record("unexpected page")
                return ([], { true })
            },
            runtimeState: LibraryRuntimeState(initial: state))
        for await line in lines where line.contains("completed") || line.contains("FAILED") { break }
        #expect(store.loadSnapshot().noLocationUIDs == Set(ids))
    }

    @Test func seriousHeatStretchesThePauseBetweenTwoPhotosAndNothingElse() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let pauses = WaitLog()
        let script = YieldScript([false, true, false])
        let crawl = LocationCrawl(throttle: .milliseconds(100), sleep: { await pauses.record($0) })
        let (lines, sink) = AsyncStream<String>.makeStream()

        await crawl.start(
            uids: [uid("a"), uid("b"), uid("c")], captureDates: [:], location: { _ in .noLocation },
            index: index, store: store, isThrottled: { script.next() }, log: { sink.yield($0) })
        for await line in lines where line.contains("completed") || line.contains("FAILED") { break }

        #expect(await pauses.values == [.milliseconds(100), .milliseconds(500), .milliseconds(100)])
    }

    @Test func crawlInsertsCoordinatesPersistsAndCompletes() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let crawl = LocationCrawl(throttle: .zero, mergeEvery: 2, saveEvery: 2)

        let uids = [uid("a"), uid("b"), uid("c")]
        await crawl.start(
            uids: uids,
            captureDates: [uid("a"): Date(timeIntervalSince1970: 1)],
            location: { u in
                u == uid("b") ? .noLocation : .found(latitude: 47.8, longitude: 13.0)
            },
            index: index,
            store: store
        )
        try await waitUntil { await index.scanProgress.phase == .completed }

        let progress = await index.scanProgress
        #expect(await index.coordinates.count == 2)
        #expect(progress.scanned == 3)
        #expect(progress.total == 3)
        #expect(progress.found == 2)
        #expect(progress.noLocation == 1)
        #expect(progress.failed == 0)
        // Persisted (encrypted) snapshot round-trips.
        let reopened = PhotoLocationStore(directory: dir)
        #expect(reopened.load().isEmpty)  // wrong key/unconfigured reads empty
        #expect(store.load().count == 2)
    }

    /// iOS can end the app while the host pauses the crawl, for example after a background window.
    @Test func aPauseOfTheHostSavesThePlacesFoundSoFar() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let crawl = LocationCrawl(throttle: .zero, mergeEvery: 50, saveEvery: 250)
        let paused = Flag()
        await crawl.start(
            uids: [uid("a"), uid("b")], captureDates: [:],
            location: { _ in
                paused.set(true)
                return .found(latitude: 47.8, longitude: 13.0)
            },
            index: index, store: store, shouldYield: { paused.get() }, hostPauses: { paused.get() })
        try await waitUntil { store.load().count == 1 }
        #expect(await index.scanProgress.phase == .scanning)
        await crawl.cancel()
    }

    @Test func emptyAndFailedProbesDoNotCrashAndAreCounted() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let crawl = LocationCrawl(throttle: .zero)

        await crawl.start(
            uids: [uid("x"), uid("y")],
            captureDates: [:],
            location: { u in u == uid("x") ? .noLocation : .failed(category: "http-429") },
            index: index,
            store: store
        )
        try await waitUntil { await index.scanProgress.phase == .completed }

        let progress = await index.scanProgress
        #expect(await index.coordinates.isEmpty)
        #expect(progress.noLocation == 1)
        #expect(progress.failed == 1)
        #expect(progress.phase == .completed)  // mixed outcome is a completed scan, not a failure
    }

    @Test func allProbesFailingReportsFailurePhaseNotNoPlaces() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let crawl = LocationCrawl(throttle: .zero)

        await crawl.start(
            uids: [uid("x"), uid("y")],
            captureDates: [:],
            location: { _ in .failed(category: "offline") },
            index: index,
            store: store
        )
        try await waitUntil { await index.scanProgress.phase == .failed }
        #expect(await index.scanProgress.phase == .failed)
    }

    @Test func firstCoordinatesPublishBeforeAllCandidatesAreScanned() async throws {
        // The map must fill progressively - pins appear after the first merged batch, not once the whole
        // run (or the thumbnail crawl) finishes.
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let crawl = LocationCrawl(throttle: .zero, mergeEvery: 1)
        let gate = Flag()  // blocks probes after the first, keeping the run "still scanning"

        let uids = (0..<5).map { uid("p\($0)") }
        await crawl.start(
            uids: uids,
            captureDates: [:],
            location: { u in
                if u != uids[0] {
                    while !gate.get() { try? await Task.sleep(for: .milliseconds(5)) }
                }
                return .found(latitude: 47.8, longitude: 13.0)
            },
            index: index,
            store: store
        )

        // First coordinate lands while the crawl is provably still running (scanning, 4 items left).
        try await waitUntil { await !index.coordinates.isEmpty }
        let midRun = await index.scanProgress
        #expect(midRun.phase == .scanning, "index must publish while the crawl is still scanning")
        #expect(midRun.scanned < uids.count)
        #expect(await index.revision > 0)

        gate.set(true)
        try await waitUntil { await index.scanProgress.phase == .completed }
        #expect(await index.coordinates.count == uids.count)
    }

    @Test func crawlSkipsAlreadyIndexedUIDs() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        await index.replaceAll([PhotoCoordinate(uid: uid("done"), latitude: 1, longitude: 2, date: .distantPast)])
        let crawl = LocationCrawl(throttle: .zero)
        let probes = Counter()

        await crawl.start(
            uids: [uid("done"), uid("new")],
            captureDates: [:],
            location: { _ in
                _ = probes.increment()
                return .found(latitude: 3, longitude: 4)
            },
            index: index,
            store: store
        )
        try await waitUntil { await index.scanProgress.phase == .completed }
        #expect(probes.value() == 1, "already-indexed uids must not be re-probed (resumable crawl)")
        #expect(await index.coordinates.count == 2)
    }

    @Test func checkpointsWalkTheInventoryOnlyWhenItChanged() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let crawl = LocationCrawl(throttle: .zero, mergeEvery: 1, saveEvery: 1)
        // Four preparation batches; the crawl asks for permission before each batch that it walks.
        let indexed = (0..<1_000).map { uid("indexed\($0)") }
        await index.markNoLocation(indexed)
        let initial = LocationCrawlInventory(uids: indexed + (0..<3).map { uid("initial\($0)") })
        let added = LocationCrawlInventory(uids: initial.uids + [uid("added")])
        let inventoryCalls = Counter()
        let probes = Counter()
        let permissionChecks = Counter()

        await crawl.start(
            uids: initial.uids,
            captureDates: [:],
            location: { _ in
                _ = probes.increment()
                return .found(latitude: 47.8, longitude: 13.0)
            },
            index: index,
            store: store,
            shouldYield: {
                _ = permissionChecks.increment()
                return false
            },
            inventory: { inventoryCalls.increment() < 4 ? initial : added }
        )
        try await waitUntil { await index.scanProgress.phase == .completed }

        #expect(await Set(index.coordinates.map(\.uid)) == Set(added.uids.suffix(4)))
        #expect(probes.value() == 4)
        // One at the start, one for each photo and two for each inventory read, plus the batches of the two lists.
        #expect(permissionChecks.value() == 1 + 4 + 2 * inventoryCalls.value() + 2 * 4)
    }

    @Test func noLocationResultsPersistAndSkipTheNextCrawl() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir)
        let index = await PhotoLocationIndex()
        let missing = uid("missing")
        let crawl = LocationCrawl(throttle: .zero, saveEvery: 1)

        await crawl.start(
            uids: [missing],
            captureDates: [:],
            location: { _ in .noLocation },
            index: index,
            store: store
        )
        try await waitUntil { await index.scanProgress.phase == .completed }
        #expect(store.loadSnapshot().noLocationUIDs == [missing])

        let reloadedIndex = await PhotoLocationIndex()
        await reloadedIndex.replaceAll(store.loadSnapshot())
        let secondProbeCount = Counter()
        await crawl.start(
            uids: [missing],
            captureDates: [:],
            location: { _ in
                _ = secondProbeCount.increment()
                return .noLocation
            },
            index: reloadedIndex,
            store: store
        )
        try await waitUntil { await reloadedIndex.scanProgress.phase == .completed }

        #expect(secondProbeCount.value() == 0)
        #expect(await reloadedIndex.scanProgress.total == 0)
    }

    #if DEBUG
        @Test func checkpointPersistenceAppendsDeltasBeforeBoundedCompaction() async throws {
            let dir = tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PhotoLocationStore(directory: dir, journalCompactionThresholdBytes: Int.max)
            store.configure(accountUID: "acct", key: SymmetricKey(size: .bits256))
            let index = await PhotoLocationIndex()
            let crawl = LocationCrawl(throttle: .zero, mergeEvery: 1, saveEvery: 1)
            let uids = (0..<8).map { uid("p\($0)") }

            await crawl.start(
                uids: uids,
                captureDates: [:],
                location: { value in
                    .found(latitude: 47.0, longitude: Double(String(value.nodeID.dropFirst(1)))! / 10)
                },
                index: index,
                store: store
            )
            try await waitUntil { await index.scanProgress.phase == .completed }

            #expect(store.persistenceMetrics().baseRewrites == 1)
            #expect(store.persistenceMetrics().journalAppends == uids.count - 1)
            #expect(store.load().count == uids.count)
        }
    #endif

    @Test func incompleteJournalTailIsRepairedBeforeTheNextDelta() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let first = uid("first")
        let second = uid("second")
        let initialStore = PhotoLocationStore(directory: dir, journalCompactionThresholdBytes: Int.max)
        initialStore.configure(accountUID: "acct", key: key)
        let initialIndex = await PhotoLocationIndex()
        let initialCrawl = LocationCrawl(throttle: .zero, saveEvery: 1)

        await initialCrawl.start(
            uids: [first],
            captureDates: [:],
            location: { _ in .found(latitude: 47.8, longitude: 13.0) },
            index: initialIndex,
            store: initialStore
        )
        try await waitUntil { await initialIndex.scanProgress.phase == .completed }

        let journal = try #require(
            try FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil
            ).first(where: { $0.pathExtension == "log" }))
        let handle = try FileHandle(forWritingTo: journal)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0xFF]))
        try handle.close()

        let store = PhotoLocationStore(directory: dir, journalCompactionThresholdBytes: Int.max)
        store.configure(accountUID: "acct", key: key)
        let index = await PhotoLocationIndex()
        await index.replaceAll(store.loadSnapshot())
        let crawl = LocationCrawl(throttle: .zero, saveEvery: 1)
        await crawl.start(
            uids: [first, second],
            captureDates: [:],
            location: { _ in .found(latitude: 48.0, longitude: 14.0) },
            index: index,
            store: store
        )
        try await waitUntil { await index.scanProgress.phase == .completed }

        #expect(Set(store.load().map(\.uid)) == Set([first, second]))
    }
}
