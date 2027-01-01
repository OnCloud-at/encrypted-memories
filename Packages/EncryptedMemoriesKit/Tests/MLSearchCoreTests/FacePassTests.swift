import Foundation
import PhotosCore
import Synchronization
import Testing

@testable import MLSearchCore

@Suite struct FacePassTests {
    private struct Analyzer: FaceAnalyzer {
        struct Failure: Error {}
        @TaskLocal static var duringAnalysis: (@Sendable () async throws -> Void)?
        @TaskLocal static var observe: (@Sendable (PhotoUID) -> Void)?
        @TaskLocal static var previewIsDecodable = true
        let version = FaceAnalysisVersion(
            detectorRevision: "r", model: MLModelDescriptor(identifier: "faces", version: 1, embeddingDimension: 2))

        func releaseMemory() async {}

        func faces(
            in input: FaceAnalysisInput, check: @Sendable () async throws -> Void
        ) async throws -> [DetectedFace]? {
            let uid = input.uid
            Self.observe?(uid)
            let broken = Data("broken".utf8)
            if uid.nodeID == "corrupt", !Self.previewIsDecodable, input.rejected == broken {
                throw FacePreviewFailure.undecodable
            }
            try await Self.duringAnalysis?()
            switch uid.nodeID {
            case "corrupt" where !Self.previewIsDecodable:
                input.reject(broken)
                throw FacePreviewFailure.undecodable
            case "missing": return nil
            case "failing", "another-failure": throw Failure()
            default:
                let vector: ContiguousArray<Float> =
                    switch uid.nodeID {
                    case "zero": [0, 0]
                    case "nan": [Float.nan, 0]
                    case "infinite": [1, .infinity]
                    case "short": [1]
                    default: [1, 0]
                    }
                return [
                    DetectedFace(
                        box: try MLNormalizedRect(x: 0, y: 0, width: 0.5, height: 0.5), quality: 1,
                        vector: vector)
                ]
            }
        }
    }

    private func uid(_ node: String) -> PhotoUID { PhotoUID(volumeID: "volume", nodeID: node) }

    private func withPass(
        access: FaceRecognitionAccess = .init(),
        clock: @escaping MLSmartSearchLifecycle.Configuration.RetryTime = MLSmartSearchLifecycle.Configuration()
            .retryNow,
        _ body: (FacePass, SQLiteFaceStore) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("face-pass-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(
            SQLiteFaceStore(
                url: directory.appendingPathComponent(SQLiteFaceStore.databaseFileName), accountIdentifier: "account",
                cipher: TestDerivedCipher(key: 0x5A)))
        defer { store.close() }
        access.enable()
        try await body(FacePass(store: store, analyzer: Analyzer(), access: access, clock: clock), store)
    }

    @Test func aDormantPhotoSurvivesStorageRefusalAndCancellationUntilTheAnalysisCommits() async throws {
        let access = FaceRecognitionAccess()
        let start = MLSmartSearchLifecycle.Configuration().retryNow()
        let elapsed = Mutex(0)
        let now: MLSmartSearchLifecycle.Configuration.RetryTime = { start + .seconds(elapsed.withLock { $0 }) }
        try await withPass(access: access, clock: now) { pass, store in
            let photo = uid("restored")
            try await pass.prepare(library: [photo])
            #expect(try await !pass.runStep(maximumPhotos: 1) { true })
            let person = try #require(try store.persons(minimumPhotos: 1).first)
            try store.apply(.update(person, [.name("Anna")]), in: [photo])
            try store.removePhotos([photo])
            try await pass.prepare(library: [photo])

            let stillDue = try await TestDerivedCipher.$beforeOpen.withValue({ throw FaceStoreError.unavailable }) {
                try await Analyzer.$duringAnalysis.withValue({ throw Analyzer.Failure() }) {
                    try await pass.runStep(maximumPhotos: 1) { true }
                }
            }
            #expect(!stillDue)
            #expect(await pass.deferredPhotos == 1)
            #expect(try store.photos(ofPeopleNamed: "Anna").isEmpty)
            elapsed.withLock { $0 = 120 }
            let cancelled = Task {
                try await TestDerivedCipher.$didSeal.withValue({ context in
                    if context.artifactNamespace == "face-photo-identity" {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }) {
                    try await pass.runStep(maximumPhotos: 1) { true }
                }
            }
            await #expect(throws: CancellationError.self) { try await cancelled.value }
            await #expect(throws: CancellationError.self) {
                try await TestDerivedCipher.$didSeal.withValue({ context in
                    if context.artifactNamespace == "face-photo-identity" { _ = access.revoke() }
                }) {
                    try await pass.runStep(maximumPhotos: 1) { true }
                }
            }
            #expect(try store.analyzedPhotos().isEmpty)
            #expect(try store.photos(ofPeopleNamed: "Anna").isEmpty)
            access.enable()
            #expect(try await !pass.runStep(maximumPhotos: 1) { true })
            #expect(try store.faces(in: photo).first?.person == person.id)
            #expect(try store.photos(ofPeopleNamed: "Anna") == [photo])
        }
    }

    @Test func aMissingOrFailingPhotoIsTriedOncePerPrepareAndNeverBlocksTheOthers() async throws {
        try await withPass { pass, store in
            try await pass.prepare(library: ["zero", "nan", "infinite", "short", "healthy"].map(uid))
            #expect(try await !pass.runStep(maximumPhotos: 5) { true })
            #expect(try store.analyzedPhotos() == [uid("healthy")])
            #expect(await pass.deferredPhotos == 4)
        }
        try await withPass { pass, store in
            let library = ["missing", "a", "b", "failing", "c"].map(uid)
            try await pass.prepare(library: library)
            #expect(try await pass.runStep(maximumPhotos: 1) { true })
            #expect(try await !pass.runStep(maximumPhotos: 4) { true })
            #expect(await pass.inputError is Analyzer.Failure)
            #expect(try store.analyzedPhotos() == [uid("a"), uid("b"), uid("c")])
            #expect(await pass.remaining == 0)

            try await pass.prepare(library: library)
            #expect(try await !pass.runStep(maximumPhotos: 4) { true })
            #expect(await pass.deferredPhotos == 2)
        }
        // Storage that fails before the analysis is not a failure of the photo, which stays due.
        try await withPass { pass, store in
            try await pass.prepare(library: ["a", "b"].map(uid))
            #expect(try await pass.runStep(maximumPhotos: 1) { true })
            store.close()
            await #expect(throws: FaceStoreError.unavailable) { try await pass.runStep(maximumPhotos: 1) { true } }
            #expect(await pass.deferredPhotos == 0)
            #expect(await pass.remaining == 1)
        }
    }

    @Test func anUndecodablePreviewWaitsForChangedPreviewData() async throws {
        for pressure in [false, true] {
            try await withPass { pass, _ in
                let corrupt = uid("corrupt")
                try await pass.prepare(library: [corrupt])
                try await Analyzer.$previewIsDecodable.withValue(false) {
                    #expect(try await !pass.runStep(maximumPhotos: 1) { true })
                    if pressure {
                        await pass.releaseMemory()
                    } else {
                        try await pass.prepare(library: [uid("other")])
                        try await pass.prepare(library: [corrupt])
                    }
                    let attempts = Atomic(0)
                    _ = try await Analyzer.$duringAnalysis.withValue({
                        _ = attempts.wrappingAdd(1, ordering: .relaxed)
                    }) {
                        try await pass.runStep(maximumPhotos: 1) { true }
                    }
                    #expect(attempts.load(ordering: .relaxed) == 0)
                }
            }
        }

        let access = FaceRecognitionAccess()
        try await withPass(access: access) { pass, store in
            let corrupt = uid("corrupt")
            #expect(!access.previews.arrived(corrupt))
            try await pass.prepare(library: [corrupt])
            try await Analyzer.$previewIsDecodable.withValue(false) {
                let more = try await pass.runStep(maximumPhotos: 1) { true }
                #expect(!more)
                let retried = try await Analyzer.$duringAnalysis.withValue({ throw Analyzer.Failure() }) {
                    try await pass.runStep(maximumPhotos: 1) { true }
                }
                #expect(!retried)
            }
            #expect(try store.analyzedPhotos().isEmpty)
            #expect(access.previews.arrived(corrupt))
            #expect(!access.previews.arrived(corrupt))
            #expect(try await !pass.runStep(maximumPhotos: 1) { true })
            #expect(try store.analyzedPhotos() == [corrupt])
            #expect(!access.previews.arrived(corrupt))
        }
    }

    @Test func aLongPassRestsFromCompletionWhileAdditionsShareTheNextTurn() async throws {
        let start = MLSmartSearchLifecycle.Configuration().retryNow()
        let elapsed = Mutex(0)
        let attempts = Mutex<[PhotoUID]>([])
        let now: MLSmartSearchLifecycle.Configuration.RetryTime = { start + .seconds(elapsed.withLock { $0 }) }
        let record: @Sendable (PhotoUID) -> Void = { photo in attempts.withLock { $0.append(photo) } }
        try await Analyzer.$observe.withValue(record) {
            for slots in 1...2 {
                elapsed.withLock { $0 = 0 }
                try await withPass(clock: now) { pass, store in
                    var library = [uid("missing")]
                    try await pass.prepare(library: library)
                    #expect(try await !pass.runStep(maximumPhotos: slots) { true })
                    for second in [25, 50, 75] {
                        elapsed.withLock { $0 = second }
                        library.insert(uid("new-\(second)"), at: 0)
                        try await pass.prepare(library: library)
                        _ = try await pass.runStep(maximumPhotos: slots) { true }
                        if second < 60 { #expect(attempts.withLock { $0.count } == second / 25 + 1) }
                    }
                    #expect(attempts.withLock { $0.dropFirst(3).first } == uid("missing"))
                    if slots == 1 { _ = try await pass.runStep(maximumPhotos: slots) { true } }
                    #expect(try store.analyzedPhotos() == Set(library.dropLast()))
                    elapsed.withLock { $0 = 500 }
                    #expect(try await !pass.runStep(maximumPhotos: slots) { true })
                    #expect(attempts.withLock { $0.count } == 5, "A second miss waits for a write")
                    attempts.withLock { $0 = [] }
                }
            }
            elapsed.withLock { $0 = 0 }
            try await withPass(clock: now) { pass, _ in
                let library = ["missing", "failing", "another-failure"].map(uid)
                try await pass.prepare(library: library)
                func turn(_ seconds: Int, _ slots: Int = 1) async throws {
                    elapsed.withLock { $0 = seconds }
                    _ = try await pass.runStep(maximumPhotos: slots) { true }
                }
                try await turn(0, 2)
                try await turn(90)
                try await turn(149)
                #expect(attempts.withLock { $0 } == library)
                try await turn(150)
                try await turn(209)
                #expect(attempts.withLock { $0 } == library + [uid("missing")])
                try await turn(210)
                try await pass.prepare(library: [uid("new")] + library)
                try await turn(340, 2)
                try await turn(459)
                #expect(attempts.withLock { $0.suffix(3) } == [uid("failing"), uid("new"), uid("another-failure")])
                try await turn(460)
                #expect(attempts.withLock { $0.count } == 8)
            }
        }
    }

    @Test func aStoppedOrCancelledStepKeepsItsPhotos() async throws {
        for warmSample in [false, true] {
            try await withPass { pass, store in
                let absent = uid("absent")
                let present = uid("present")
                try await pass.prepare(library: [absent, uid("unfinished")])
                #expect(try await pass.runStep(maximumPhotos: 1) { true })
                let old = try #require(try store.faces(in: absent).first?.person)
                if !warmSample { store.releaseMemory() }
                let removed = try TestDerivedCipher.$beforeOpen.withValue(
                    { throw FaceStoreError.unavailable },
                    operation: { try store.removePhotos([absent]) })
                #expect(!removed.changed && removed.refused)
                #expect(try store.analyzedPhotos() == [absent])

                try await pass.prepare(library: [present])
                #expect(try await !pass.runStep(maximumPhotos: 1) { true })
                let current = try #require(try store.faces(in: present).first?.person)
                #expect(current != old, "a refused absent photo cannot seed a comparison group")
            }
        }
        try await withPass { pass, store in
            let library = ["a", "b", "c"].map(uid)
            try await pass.prepare(library: library)
            for turn in 0..<4 {
                let attempts = Atomic(0)
                _ = try await Analyzer.$duringAnalysis.withValue({
                    _ = attempts.wrappingAdd(1, ordering: .relaxed)
                }) {
                    try await pass.runStep(maximumPhotos: 2) { attempts.load(ordering: .relaxed) < 2 }
                }
                if turn == 0 { #expect(try store.analyzedPhotos().isEmpty) }
            }
            #expect(try store.analyzedPhotos() == Set(library))
            #expect(await pass.deferredPhotos == 0)
        }
        try await withPass { pass, store in
            try await pass.prepare(library: [uid("slow"), uid("tail")])
            for _ in 0..<2 {
                let current = Atomic(true)
                _ = try await Analyzer.$duringAnalysis.withValue({
                    current.store(false, ordering: .relaxed)
                }) {
                    try await pass.runStep(maximumPhotos: 1, isCurrent: { current.load(ordering: .relaxed) }) { true }
                }
            }
            #expect(await pass.remaining == 2)
            for _ in 0..<2 {
                let permit = Atomic(true)
                _ = try await Analyzer.$duringAnalysis.withValue({
                    permit.store(false, ordering: .relaxed)
                }) {
                    try await pass.runStep(maximumPhotos: 1) { permit.load(ordering: .relaxed) }
                }
            }
            #expect(try await !pass.runStep(maximumPhotos: 1) { true })
            #expect(await pass.deferredPhotos == 1)
            #expect(try store.analyzedPhotos() == [uid("tail")])
        }
        try await withPass { pass, store in
            try await pass.prepare(library: [uid("a")])
            let permit = Atomic(true)
            let pending = try await Analyzer.$duringAnalysis.withValue({
                permit.store(false, ordering: .relaxed)
            }) {
                try await pass.runStep(maximumPhotos: 1) { permit.load(ordering: .relaxed) }
            }
            #expect(pending)
            #expect(try store.analyzedPhotos().isEmpty)
        }
        try await withPass { pass, store in
            try await pass.prepare(library: [uid("a"), uid("b")])
            #expect(try await pass.runStep(maximumPhotos: 2) { false })
            let cancelled = Task {
                try await Analyzer.$duringAnalysis.withValue({ withUnsafeCurrentTask { $0?.cancel() } }) {
                    try await pass.runStep(maximumPhotos: 2) { true }
                }
            }
            await #expect(throws: CancellationError.self) { try await cancelled.value }
            #expect(try store.analyzedPhotos().isEmpty)
            // Releasing the model can cancel inference without cancelling the step.
            let attempts = Atomic(0)
            let pending = try await Analyzer.$duringAnalysis.withValue({
                if attempts.wrappingAdd(1, ordering: .relaxed).oldValue == 1 { throw CancellationError() }
            }) {
                try await pass.runStep(maximumPhotos: 2) { true }
            }
            #expect(pending)
            #expect(try store.analyzedPhotos() == [uid("a")])
            #expect(try await pass.runStep(maximumPhotos: 2) { true } == false)
            #expect(try store.analyzedPhotos().count == 2)
        }

        try await withPass { pass, store in
            try await pass.prepare(library: [uid("a"), uid("b")])
            let remaining = [uid("b")]
            let hasMore = try await Analyzer.$duringAnalysis.withValue({
                try await pass.prepare(library: remaining)
            }) {
                try await pass.runStep(maximumPhotos: 1) { true }
            }
            #expect(hasMore)
            #expect(try store.analyzedPhotos().isEmpty)
        }

        try await withPass { pass, store in
            let a = uid("a")
            let b = uid("b")
            try await pass.prepare(library: [a, b])
            let analyzed = Atomic(0)
            // Change the queue after both analyses, at the final membership check.
            let hasMore = try await Analyzer.$duringAnalysis.withValue({
                _ = analyzed.wrappingAdd(1, ordering: .relaxed)
            }) {
                try await pass.runStep(
                    maximumPhotos: 2,
                    isCurrent: {
                        if analyzed.load(ordering: .relaxed) == 2 { try? await pass.prepare(library: [b, a]) }
                        return true
                    }
                ) { true }
            }
            #expect(analyzed.load(ordering: .relaxed) == 2)
            #expect(hasMore)
            #expect(try store.analyzedPhotos().isEmpty)
        }

        try await withPass { pass, store in
            let library = ["a", "b", "c"].map(uid)
            let box = try MLNormalizedRect(x: 0, y: 0, width: 0.5, height: 0.5)
            let first = DetectedFace(box: box, quality: 1, vector: [0.4, 0.9])
            let second = DetectedFace(box: box, quality: 1, vector: [1, 0])
            try store.replaceFaces(
                [FaceAnalysis(uid: library[0], faces: [first]), FaceAnalysis(uid: library[1], faces: [second])],
                version: Analyzer().version)
            let target = try #require(try store.faces(in: library[0]).first?.person)
            let source = try #require(try store.faces(in: library[1]).first?.person)
            try await pass.prepare(library: library)
            let people = try store.persons(minimumPhotos: 1).sorted { $0.id == target && $1.id != target }
            let change = try await Analyzer.$duringAnalysis.withValue({
                _ = try store.merge(people, winner: target, choices: nil, in: Set(library))
            }) {
                try await pass.runStep(maximumPhotos: 1) { true }
            }
            #expect(!change)
            #expect(try store.persons(minimumPhotos: 1, matching: source).isEmpty)
            #expect(try store.visiblePhotos(of: target, in: Set(library)) == Set(library))
        }
    }
}
