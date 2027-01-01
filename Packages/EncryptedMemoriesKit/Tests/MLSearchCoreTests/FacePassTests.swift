import Foundation
import PhotosCore
import Synchronization
import Testing

@testable import MLSearchCore

@Suite struct FacePassTests {
    private struct Analyzer: FaceAnalyzer {
        struct Failure: Error {}
        @TaskLocal static var duringAnalysis: (@Sendable () async throws -> Void)?
        @TaskLocal static var previewIsDecodable = true
        let version = FaceAnalysisVersion(
            detectorRevision: "r", model: MLModelDescriptor(identifier: "faces", version: 1, embeddingDimension: 2))

        func releaseMemory() async {}

        func faces(in uid: PhotoUID, check: @Sendable () async throws -> Void) async throws -> [DetectedFace]? {
            try await Self.duringAnalysis?()
            switch uid.nodeID {
            case "corrupt" where !Self.previewIsDecodable: throw FacePreviewFailure.undecodable(version: "broken")
            case "missing": return nil
            case "failing": throw Failure()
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

        func previewHasChanged(for uid: PhotoUID, since version: String) -> Bool {
            Self.previewIsDecodable
        }
    }

    private func uid(_ node: String) -> PhotoUID { PhotoUID(volumeID: "volume", nodeID: node) }

    private func withPass(
        access: FaceRecognitionAccess = .init(), _ body: (FacePass, SQLiteFaceStore) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("face-pass-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(
            SQLiteFaceStore(
                url: directory.appendingPathComponent(SQLiteFaceStore.databaseFileName), accountIdentifier: "account",
                cipher: TestDerivedCipher(key: 0x5A)))
        defer { store.close() }
        access.enable()
        try await body(FacePass(store: store, analyzer: Analyzer(), access: access), store)
    }

    @Test func aDormantPhotoSurvivesStorageRefusalAndCancellationUntilTheAnalysisCommits() async throws {
        let access = FaceRecognitionAccess()
        try await withPass(access: access) { pass, store in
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
            await pass.retryDeferred()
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
            await #expect(throws: Analyzer.Failure.self) { try await pass.runStep(maximumPhotos: 4) { true } }
            #expect(try store.analyzedPhotos() == [uid("a"), uid("b")])
            #expect(try await pass.runStep(maximumPhotos: 4) { true } == false)
            #expect(try store.analyzedPhotos() == [uid("a"), uid("b"), uid("c")])

            try await pass.prepare(library: library)
            await #expect(throws: Analyzer.Failure.self) { try await pass.runStep(maximumPhotos: 4) { true } }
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
                        await pass.retryDeferred()
                    } else {
                        try await pass.prepare(library: [uid("other")])
                        try await pass.prepare(library: [corrupt])
                    }
                    await #expect(throws: Analyzer.Failure.self) {
                        try await Analyzer.$duringAnalysis.withValue({ throw Analyzer.Failure() }) {
                            try await pass.runStep(maximumPhotos: 1) { true }
                        }
                    }
                }
            }
        }

        try await withPass { pass, store in
            let corrupt = uid("corrupt")
            try await pass.prepare(library: [corrupt])
            try await Analyzer.$previewIsDecodable.withValue(false) {
                let more = try await pass.runStep(maximumPhotos: 1) { true }
                #expect(!more)
                await pass.retryDeferred()
                let retried = try await Analyzer.$duringAnalysis.withValue({ throw Analyzer.Failure() }) {
                    try await pass.runStep(maximumPhotos: 1) { true }
                }
                #expect(!retried)
            }
            #expect(try store.analyzedPhotos().isEmpty)
            await pass.retryDeferred()
            #expect(try await !pass.runStep(maximumPhotos: 1) { true })
            #expect(try store.analyzedPhotos() == [corrupt])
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
