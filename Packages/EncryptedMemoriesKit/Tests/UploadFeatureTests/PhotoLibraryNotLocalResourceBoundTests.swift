import Photos
import XCTest

@testable import PhotoLibraryBackupAdapter
@testable import PhotosCore
@testable import UploadCore

/// The no-progress bound of a networked request for a resource that is not local (#1674). A request that Photos keeps
/// in its availability change without moving must end at the bound, cancel the PhotoKit request, and let the row wait,
/// while a download that keeps moving is never cut and a read on the device keeps only its inactivity bound.
final class PhotoLibraryNotLocalResourceBoundTests: XCTestCase {
    // MARK: Liveness guard with a manual clock

    func testZeroProgressCallbacksDoNotExtendTheNoProgressBound() async throws {
        let clock = ManualUptime()
        let cancellations = RequestCancellations()
        let liveness = Self.networkedGuard(clock: clock, cancellations: cancellations)
        let request = Task { try await liveness.waitForCompletion { 7 } }
        while !liveness.hasRegisteredRequest { await Task.yield() }

        // Photos reports 0 again and again while it does not move: activity, but no progress.
        for _ in 0..<5 {
            clock.advance(by: 10)
            liveness.markProgress(0)
            XCTAssertFalse(liveness.checkForStall())
        }
        clock.advance(by: 9)
        liveness.markProgress(0)
        XCTAssertFalse(liveness.checkForStall(), "59 seconds without progress stay inside the bound")
        clock.advance(by: 1)
        XCTAssertTrue(liveness.checkForStall(), "60 seconds without progress end the request")
        await assertThrows(PhotoLibraryResourceResolver.NotLocalResourceNoProgressError.self) {
            _ = try await self.awaitBounded(5) { try await request.value }
        }
        XCTAssertEqual(cancellations.values, [7], "the bound really cancels the PhotoKit request")

        // A late native completion after the bound is ignored: no second resume, no second cancel.
        liveness.complete(error: nil)
        XCTAssertEqual(cancellations.values, [7])
    }

    func testALargeDownloadWithRisingProgressIsNeverCut() async throws {
        let clock = ManualUptime()
        let cancellations = RequestCancellations()
        let liveness = Self.networkedGuard(clock: clock, cancellations: cancellations)
        let request = Task { try await liveness.waitForCompletion { 8 } }
        while !liveness.hasRegisteredRequest { await Task.yield() }

        // A 3.7 GB original on a 10 Mbit/s line: about 3,000 seconds, one more percent every 30 seconds.
        for step in 1...100 {
            clock.advance(by: 30)
            liveness.markProgress(Double(step) / 100)
            XCTAssertFalse(liveness.checkForStall(), "a moving download is never cut (step \(step))")
        }
        // Photos then hands out the bytes; each chunk is progress too.
        for _ in 0..<10 {
            clock.advance(by: 50)
            liveness.receiveData {}
            XCTAssertFalse(liveness.checkForStall())
        }
        XCTAssertGreaterThan(clock.value, 600, "the download ran far longer than the earlier absolute bound")
        liveness.complete(error: nil)
        _ = try await awaitBounded(5) { try await request.value }
        XCTAssertEqual(cancellations.values, [], "a download that completes is never cancelled")
    }

    func testReceivedBytesCountAsProgressAndALowerFractionDoesNot() async throws {
        let clock = ManualUptime()
        let cancellations = RequestCancellations()
        let liveness = Self.networkedGuard(clock: clock, cancellations: cancellations)
        let request = Task { try await liveness.waitForCompletion { 9 } }
        while !liveness.hasRegisteredRequest { await Task.yield() }

        liveness.markProgress(0.5)
        clock.advance(by: 59)
        liveness.receiveData {}
        clock.advance(by: 59)
        XCTAssertFalse(liveness.checkForStall(), "a received chunk resets the bound")
        liveness.markProgress(0.4)
        clock.advance(by: 1)
        XCTAssertTrue(liveness.checkForStall(), "a fraction below the highest one is not progress")
        await assertThrows(PhotoLibraryResourceResolver.NotLocalResourceNoProgressError.self) {
            _ = try await self.awaitBounded(5) { try await request.value }
        }
        XCTAssertEqual(cancellations.values, [9])
    }

    func testAReadWithoutANoProgressBoundCountsOnlyRealProgressForItsInactivityBound() async throws {
        let clock = ManualUptime()
        let cancellations = RequestCancellations()
        let liveness = PhotoKitResourceRequestLivenessGuard<Int>(
            stallTimeout: 180, pollInterval: 5, automaticallyStartsWatchdog: false, now: { clock.value },
            cancelRequest: { cancellations.record($0) })
        let request = Task { try await liveness.waitForCompletion { 11 } }
        while !liveness.hasRegisteredRequest { await Task.yield() }

        // A read that keeps moving, for example from a slow network volume, has no limit.
        for step in 1...20 {
            clock.advance(by: 100)
            liveness.markProgress(Double(step) / 40)
            XCTAssertFalse(liveness.checkForStall(), "a moving read is never cut (step \(step))")
        }
        // Callbacks that repeat the same fraction do not keep it alive: 180 seconds without progress end it.
        for _ in 0..<3 {
            clock.advance(by: 50)
            liveness.markProgress(0.5)
            XCTAssertFalse(liveness.checkForStall())
        }
        clock.advance(by: 29)
        XCTAssertFalse(liveness.checkForStall())
        clock.advance(by: 1)
        XCTAssertTrue(liveness.checkForStall(), "repeated callbacks without progress end the read at 180 seconds")
        await assertThrows(URLError.self) {
            _ = try await self.awaitBounded(5) { try await request.value }
        }
        XCTAssertEqual(cancellations.values, [11])
    }

    func testAFractionThatStartsAgainCountsAsProgressOnceItRises() async throws {
        let clock = ManualUptime()
        let cancellations = RequestCancellations()
        let liveness = Self.networkedGuard(clock: clock, cancellations: cancellations)
        let request = Task { try await liveness.waitForCompletion { 13 } }
        while !liveness.hasRegisteredRequest { await Task.yield() }

        clock.advance(by: 30)
        liveness.markProgress(0.8)
        // Photos starts the transfer again from 0; the rising fractions after it are progress.
        clock.advance(by: 30)
        liveness.markProgress(0)
        for step in 1...10 {
            clock.advance(by: 30)
            liveness.markProgress(Double(step) / 20)
            XCTAssertFalse(liveness.checkForStall(), "the restarted transfer moves (step \(step))")
        }
        liveness.complete(error: nil)
        _ = try await awaitBounded(5) { try await request.value }
        XCTAssertEqual(cancellations.values, [])
    }

    func testAFractionOutsideZeroToOneIsNeitherProgressNorTheMaximum() async throws {
        let invalid: [Double] = [.infinity, 1.5, .nan, -0.5]
        // Invalid values alone are not progress: the bound ends the request.
        let clock = ManualUptime()
        let cancellations = RequestCancellations()
        let stalled = Self.networkedGuard(clock: clock, cancellations: cancellations)
        let stalledRequest = Task { try await stalled.waitForCompletion { 14 } }
        while !stalled.hasRegisteredRequest { await Task.yield() }
        for value in invalid {
            clock.advance(by: 15)
            stalled.markProgress(value)
        }
        XCTAssertTrue(stalled.checkForStall(), "60 seconds of invalid fractions are no progress")
        await assertThrows(PhotoLibraryResourceResolver.NotLocalResourceNoProgressError.self) {
            _ = try await self.awaitBounded(5) { try await stalledRequest.value }
        }

        // Invalid values do not become the maximum: a later valid fraction is still progress.
        let laterClock = ManualUptime()
        let moving = Self.networkedGuard(clock: laterClock, cancellations: cancellations)
        let movingRequest = Task { try await moving.waitForCompletion { 15 } }
        while !moving.hasRegisteredRequest { await Task.yield() }
        for value in invalid { moving.markProgress(value) }
        for step in 1...10 {
            laterClock.advance(by: 30)
            moving.markProgress(Double(step) / 20)
            XCTAssertFalse(moving.checkForStall(), "a valid fraction after invalid ones moves (step \(step))")
        }
        moving.complete(error: nil)
        _ = try await awaitBounded(5) { try await movingRequest.value }
        XCTAssertEqual(cancellations.values, [14])
    }

    func testCancellingTheWaitCancelsTheRequestUnderTheBound() async throws {
        let clock = ManualUptime()
        let cancellations = RequestCancellations()
        let liveness = Self.networkedGuard(clock: clock, cancellations: cancellations)
        let request = Task { try await liveness.waitForCompletion { 12 } }
        while !liveness.hasRegisteredRequest { await Task.yield() }

        request.cancel()
        await assertThrows(CancellationError.self) {
            _ = try await self.awaitBounded(5) { try await request.value }
        }
        XCTAssertEqual(cancellations.values, [12], "a cancelled wait really cancels the request")
    }

    // MARK: requestData with an injected PhotoKit seam

    func testABlockedNotLocalRequestEndsAtTheBoundCancelsAndWaitsAsAStalledSource() async throws {
        let cancellations = RequestCancellations()
        let clock = ManualUptime()
        let blocked = Self.startBlockedRequest(id: 99, cancellations: cancellations, clock: clock, silentFor: 60)
        // Another request finishes while the first one is blocked.
        var received = Data()
        try await PhotoLibraryResourceResolver.requestData(
            for: PHAssetResource(), networkAccessAllowed: true,
            progressGate: PhotoLibraryResourceResolver.FractionProgressGate { _ in },
            seam: Self.deliveredSeam(id: 100, payload: Data([1, 2, 3]), cancellations: cancellations)
        ) { received.append($0) }
        XCTAssertEqual(received, Data([1, 2, 3]))

        await assertThrows(PhotoLibraryResourceResolver.NotLocalResourceNoProgressError.self) {
            _ = try await self.awaitBounded(5) { try await blocked.value }
        }
        XCTAssertEqual(cancellations.values, [99], "the bound really cancelled the PhotoKit request")
        // The row waits as a stalled Photos source; it never uploads without the resource.
        XCTAssertEqual(
            PhotoLibraryResourceResolver.normalizedPhotoKitError(
                PhotoLibraryResourceResolver.NotLocalResourceNoProgressError(), filename: "Adjustments.plist"
            ) as? UploadError,
            .sourceUnavailable("Adjustments.plist", stalledRequest: true))
    }

    func testARepeatedBlockedRequestIsBoundedAndCancelledAgain() async throws {
        let cancellations = RequestCancellations()
        for id in [21, 22] {
            let blocked = Self.startBlockedRequest(
                id: PHAssetResourceDataRequestID(id), cancellations: cancellations, clock: ManualUptime(),
                silentFor: 60)
            await assertThrows(PhotoLibraryResourceResolver.NotLocalResourceNoProgressError.self) {
                _ = try await self.awaitBounded(5) { try await blocked.value }
            }
        }
        XCTAssertEqual(cancellations.values, [21, 22], "each repeated request is cancelled once")
    }

    /// A photo whose first byte always comes after 70 seconds fails its first try at the 60-second bound and backs
    /// up on its second, whose bound is 120 seconds: the longest wait for a first byte stays at 180 seconds.
    func testAFirstByteAfterSeventySecondsFailsTheFirstTryAndArrivesOnTheSecond() async throws {
        XCTAssertEqual(
            [0, 1, 2, 3, 40].map {
                PhotoLibraryResourceResolver.noProgressBound(base: 60, afterWaits: $0, cap: 180)
            }, [60, 120, 180, 180, 180])
        let cancellations = RequestCancellations()
        let clock = ManualUptime()
        var results: [String] = []
        for waits in 0...1 {
            let seam = Self.firstByteSeam(
                id: PHAssetResourceDataRequestID(60 + waits), after: 70, clock: clock, cancellations: cancellations)
            let received = ReceivedBytes()
            let request = Task {
                try await PhotoLibraryResourceResolver.requestData(
                    for: PHAssetResource(), networkAccessAllowed: true,
                    progressGate: PhotoLibraryResourceResolver.FractionProgressGate { _ in }, photosWaits: waits,
                    seam: seam
                ) { received.append($0) }
            }
            do {
                _ = try await awaitBounded(5) { try await request.value }
                results.append(received.value == Data([7]) ? "received" : "empty")
            } catch is PhotoLibraryResourceResolver.NotLocalResourceNoProgressError {
                results.append("stalled")
            }
        }
        XCTAssertEqual(results, ["stalled", "received"])
        XCTAssertEqual(cancellations.values, [60], "only the first try is cancelled")
    }

    func testCancellingTheResolveReallyCancelsThePhotoKitRequest() async throws {
        let cancellations = RequestCancellations()
        let signal = StartSignal()
        let task = Self.startBlockedRequest(
            id: 55, cancellations: cancellations, clock: ManualUptime(), silentFor: 0, signal: signal)
        while !signal.isStarted { await Task.yield() }

        task.cancel()
        await assertThrows(CancellationError.self) {
            _ = try await self.awaitBounded(5) { try await task.value }
        }
        XCTAssertEqual(cancellations.values, [55], "a cancelled request really cancels the PhotoKit request")
    }

    func testAReadOnTheDeviceGetsNoNoProgressBound() async throws {
        let cancellations = RequestCancellations()
        let signal = StartSignal()
        // 100 seconds without progress: past the 60-second bound, inside the 180-second inactivity bound.
        let local = Self.startBlockedRequest(
            id: 31, cancellations: cancellations, clock: ManualUptime(), silentFor: 100, signal: signal,
            networkAccessAllowed: false)
        while !signal.isStarted { await Task.yield() }

        await assertThrows(TestWaitTimeout.self) {
            _ = try await self.awaitBounded(0.5) { try await local.value }
        }
        XCTAssertEqual(cancellations.values, [], "the no-progress bound does not apply to a read on the device")
        local.cancel()
        await assertThrows(CancellationError.self) {
            _ = try await self.awaitBounded(5) { try await local.value }
        }
        XCTAssertEqual(cancellations.values, [31])
    }

    func testRisingProgressFromPhotosKeepsARequestAlivePastItsBound() async throws {
        let cancellations = RequestCancellations()
        let clock = ManualUptime()
        // Photos reports a higher fraction every 30 seconds for 600 seconds, ten times the bound, then hands out the
        // bytes. Each step also waits briefly in real time, so the watchdog checks between the steps.
        let seam = PhotoLibraryResourceResolver.PhotoKitDataRequestSeam(
            start: { _, options, dataHandler, completionHandler in
                // PhotoKit calls its handlers on its own serial queue; one queue plays that part here.
                let handlers = PhotoKitHandlers(
                    progress: options.progressHandler, data: dataHandler, completion: completionHandler)
                DispatchQueue(label: "photokit-handlers").async {
                    for step in 1...20 {
                        Thread.sleep(forTimeInterval: 0.03)
                        clock.advance(by: 30)
                        handlers.progress?(Double(step) / 20)
                    }
                    handlers.data(Data([4, 5]))
                    handlers.completion(nil)
                }
                return 41
            },
            cancel: { cancellations.record(Int($0)) },
            now: { clock.value },
            stallTimeout: 180, pollInterval: 0.01, automaticallyStartsWatchdog: true, noProgressBound: 60)
        let received = ReceivedBytes()
        let request = Task {
            try await PhotoLibraryResourceResolver.requestData(
                for: PHAssetResource(), networkAccessAllowed: true,
                progressGate: PhotoLibraryResourceResolver.FractionProgressGate { _ in }, seam: seam
            ) { received.append($0) }
        }
        _ = try await awaitBounded(10) { try await request.value }
        XCTAssertEqual(received.value, Data([4, 5]), "the moving download completes")
        XCTAssertEqual(cancellations.values, [], "a moving download is never cancelled")
    }

    func testTheProductionSeamUsesTheNamedBounds() {
        let seam = PhotoLibraryResourceResolver.PhotoKitDataRequestSeam.production
        XCTAssertEqual(seam.noProgressBound, 60)
        XCTAssertEqual(PhotoLibraryResourceResolver.notLocalNoProgressTimeout, 60)
        XCTAssertEqual(seam.stallTimeout, 180, "the inactivity bound of every read is unchanged")
        XCTAssertEqual(seam.pollInterval, 5, "the bound lands within one poll")
    }

    func testTheWaitLogLineCarriesOnlyTypeCountAndSeconds() {
        XCTAssertEqual(PhotoLibraryResourceResolver.resourceTypeLabel(.adjustmentData), "adj")
        XCTAssertEqual(PhotoLibraryResourceResolver.resourceTypeLabel(.photo), "photo")
        XCTAssertEqual(
            PhotoLibraryResourceResolver.requestWaitFields(type: "adj", count: 3, waited: 61.4),
            ["type": "adj", "count": "3", "waitedS": "61"])
    }

    // MARK: Seams and helpers

    static func networkedGuard(
        clock: ManualUptime, cancellations: RequestCancellations
    ) -> PhotoKitResourceRequestLivenessGuard<Int> {
        PhotoKitResourceRequestLivenessGuard<Int>(
            stallTimeout: 180, pollInterval: 5, noProgressTimeout: 60, automaticallyStartsWatchdog: false,
            now: { clock.value },
            noProgressError: { PhotoLibraryResourceResolver.NotLocalResourceNoProgressError() },
            cancelRequest: { cancellations.record($0) })
    }

    /// Starts one resource request that never calls a handler, as its own task: Photos holds it in its availability
    /// change and never moves. The request moves `clock` on by `silentFor` when it starts.
    static func startBlockedRequest(
        id: PHAssetResourceDataRequestID,
        cancellations: RequestCancellations,
        clock: ManualUptime,
        silentFor: TimeInterval,
        signal: StartSignal? = nil,
        networkAccessAllowed: Bool = true
    ) -> Task<Int, Error> {
        let seam = blockedSeam(
            id: id, cancellations: cancellations, clock: clock, silentFor: silentFor, signal: signal)
        return Task { () -> Int in
            try await PhotoLibraryResourceResolver.requestData(
                for: PHAssetResource(), networkAccessAllowed: networkAccessAllowed,
                progressGate: PhotoLibraryResourceResolver.FractionProgressGate { _ in }, seam: seam
            ) { _ in }
            return 0
        }
    }

    /// A request that never calls a handler. On a manual clock, it moves the clock on by `silentFor` when it starts;
    /// the watchdog checks every 10 ms of real time. Production bounds: 60 seconds, 180 seconds of inactivity.
    static func blockedSeam(
        id: PHAssetResourceDataRequestID,
        cancellations: RequestCancellations,
        clock: ManualUptime,
        silentFor: TimeInterval,
        signal: StartSignal? = nil
    ) -> PhotoLibraryResourceResolver.PhotoKitDataRequestSeam {
        PhotoLibraryResourceResolver.PhotoKitDataRequestSeam(
            start: { _, _, _, _ in
                clock.advance(by: silentFor)
                signal?.mark()
                return id
            },
            cancel: { cancellations.record(Int($0)) },
            now: { clock.value },
            stallTimeout: 180, pollInterval: 0.01, automaticallyStartsWatchdog: true, noProgressBound: 60)
    }

    /// A request whose first byte comes `after` seconds of silence: it moves the clock on, gives the watchdog real
    /// time to check, then hands out one byte and completes.
    static func firstByteSeam(
        id: PHAssetResourceDataRequestID, after silence: TimeInterval, clock: ManualUptime,
        cancellations: RequestCancellations
    ) -> PhotoLibraryResourceResolver.PhotoKitDataRequestSeam {
        PhotoLibraryResourceResolver.PhotoKitDataRequestSeam(
            start: { _, _, dataHandler, completionHandler in
                let handlers = PhotoKitHandlers(progress: nil, data: dataHandler, completion: completionHandler)
                clock.advance(by: silence)
                DispatchQueue(label: "photokit-handlers").asyncAfter(deadline: .now() + .milliseconds(300)) {
                    handlers.data(Data([7]))
                    handlers.completion(nil)
                }
                return id
            },
            cancel: { cancellations.record(Int($0)) },
            now: { clock.value },
            stallTimeout: 180, pollInterval: 0.01, automaticallyStartsWatchdog: true, noProgressBound: 60)
    }

    /// A request that delivers its data and completes, like a healthy download.
    private static func deliveredSeam(
        id: PHAssetResourceDataRequestID, payload: Data, cancellations: RequestCancellations
    ) -> PhotoLibraryResourceResolver.PhotoKitDataRequestSeam {
        PhotoLibraryResourceResolver.PhotoKitDataRequestSeam(
            start: { _, _, dataHandler, completionHandler in
                dataHandler(payload)
                completionHandler(nil)
                return id
            },
            cancel: { cancellations.record(Int($0)) },
            now: { ProcessInfo.processInfo.systemUptime },
            stallTimeout: 60, pollInterval: 0.02, automaticallyStartsWatchdog: true, noProgressBound: 30)
    }

    private func assertThrows<E: Error>(
        _ type: E.Type, file: StaticString = #filePath, line: UInt = #line,
        _ work: @escaping () async throws -> Void
    ) async {
        do {
            try await work()
            XCTFail("expected \(E.self)", file: file, line: line)
        } catch is E {
            // Expected.
        } catch {
            XCTFail("expected \(E.self), got \(error)", file: file, line: line)
        }
    }

    /// Awaits `work` but fails with `TestWaitTimeout` after `seconds`, even when `work` never ends: the result comes
    /// from whichever of the two finishes first, and the other one is cancelled and not awaited.
    func awaitBounded<T: Sendable>(
        _ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let first = FirstResult<T>()
        return try await withCheckedThrowingContinuation { continuation in
            first.install(continuation)
            let worker = Task {
                do { first.resume(.success(try await work())) } catch { first.resume(.failure(error)) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if first.resume(.failure(TestWaitTimeout())) { worker.cancel() }
            }
        }
    }
}

struct TestWaitTimeout: Error {}

/// Resumes one continuation with the first result only.
private final class FirstResult<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    func install(_ continuation: CheckedContinuation<T, Error>) {
        lock.withLock { self.continuation = continuation }
    }

    @discardableResult
    func resume(_ result: Result<T, Error>) -> Bool {
        let taken: CheckedContinuation<T, Error>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        taken?.resume(with: result)
        return taken != nil
    }
}

final class ReceivedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = Data()

    func append(_ data: Data) {
        lock.withLock { stored.append(data) }
    }

    var value: Data { lock.withLock { stored } }
}

/// The handlers of one PhotoKit request, handed to the queue that calls them.
private final class PhotoKitHandlers: @unchecked Sendable {
    let progress: PHAssetResourceProgressHandler?
    let data: (Data) -> Void
    let completion: (Error?) -> Void

    init(
        progress: PHAssetResourceProgressHandler?, data: @escaping (Data) -> Void,
        completion: @escaping (Error?) -> Void
    ) {
        self.progress = progress
        self.data = data
        self.completion = completion
    }
}

final class StartSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false

    func mark() {
        lock.withLock { started = true }
    }

    var isStarted: Bool { lock.withLock { started } }
}

/// A resolver whose resolve of `stalled` runs the real PhotoKit request bridge, with the production bounds and the
/// row's stored Photos waits, against a request that never moves: on a manual clock, the request stays silent for
/// `silentFor` seconds, past every bound, and throws what the photo library resolver throws. Every other row resolves
/// through `inner`.
final class StallingPhotoKitResolver: BackupResourceResolving, @unchecked Sendable {
    private let inner: any BackupResourceResolving
    private let stalled: Set<String>
    private let silentFor: TimeInterval
    private let clock = ManualUptime()
    /// The folder files a pass may claim; nil admits every row.
    var claimFilter: BackupFileClaimFilter?
    let cancellations = RequestCancellations()
    private let lock = NSLock()
    private var stalledResolves: [String: Int] = [:]
    private var order: [String] = []
    private var activeResolves = 0
    private var peakResolves = 0

    init(inner: any BackupResourceResolving, stalled: Set<String>, silentFor: TimeInterval = 181) {
        self.inner = inner
        self.stalled = stalled
        self.silentFor = silentFor
    }

    convenience init(inner: any BackupResourceResolving, stalled: String) {
        self.init(inner: inner, stalled: [stalled])
    }

    /// The resolves of every stalled row together.
    func fileClaimFilter() -> BackupFileClaimFilter? { claimFilter }

    var stalledResolveCount: Int { lock.withLock { stalledResolves.values.reduce(0, +) } }
    func stalledResolveCount(of identifier: String) -> Int { lock.withLock { stalledResolves[identifier] ?? 0 } }
    /// The identifiers in the order their resolves began.
    var resolveOrder: [String] { lock.withLock { order } }
    /// The most resolves that ran at once. The runner resolves inside the heavy-work permit, so one permit means one.
    var peakConcurrentResolves: Int { lock.withLock { peakResolves } }

    func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
        try await resolve(entry, onPreparationProgress: { _ in })
    }

    func resolve(
        _ entry: UploadBackupSyncQueueEntry, onPreparationProgress: @escaping BackupResourcePreparationHandler
    ) async throws -> BackupResolvedResource? {
        try await resolve(
            entry, onPreparationProgress: onPreparationProgress, readAdmission: { _ in },
            omittingMissingPairedVideo: false, omittingMissingEditRecipe: .never)
    }

    func resolve(
        _ entry: UploadBackupSyncQueueEntry,
        onPreparationProgress: @escaping BackupResourcePreparationHandler,
        readAdmission: @escaping BackupResourceReadAdmission,
        omittingMissingPairedVideo: Bool,
        omittingMissingEditRecipe: BackupEditRecipeOmission
    ) async throws -> BackupResolvedResource? {
        lock.withLock {
            activeResolves += 1
            peakResolves = max(peakResolves, activeResolves)
            order.append(entry.source.identifier)
        }
        defer { lock.withLock { activeResolves -= 1 } }
        guard stalled.contains(entry.source.identifier) else {
            return try await inner.resolve(
                entry, onPreparationProgress: onPreparationProgress, readAdmission: readAdmission,
                omittingMissingPairedVideo: omittingMissingPairedVideo,
                omittingMissingEditRecipe: omittingMissingEditRecipe)
        }
        lock.withLock { stalledResolves[entry.source.identifier, default: 0] += 1 }
        do {
            try await PhotoLibraryResourceResolver.requestData(
                for: PHAssetResource(), networkAccessAllowed: true,
                progressGate: PhotoLibraryResourceResolver.FractionProgressGate { _ in },
                photosWaits: BackupSyncRunner.photosWaits(of: entry),
                seam: PhotoLibraryNotLocalResourceBoundTests.blockedSeam(
                    id: 77, cancellations: cancellations, clock: clock, silentFor: silentFor)
            ) { _ in }
        } catch {
            throw PhotoLibraryResourceResolver.normalizedPhotoKitError(error, filename: entry.originalFilename)
        }
        return nil
    }
}
