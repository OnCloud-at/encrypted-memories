import Foundation
import PhotosCore
import Synchronization
import Testing

@testable import MLSearchCore

@Suite struct FacePassTests {
    private struct Analyzer: FaceAnalyzer {
        struct Failure: Error {}
        @TaskLocal static var duringAnalysis: (@Sendable () async throws -> Void)?
        let version = FaceAnalysisVersion(
            detectorRevision: "r", model: MLModelDescriptor(identifier: "faces", version: 1, embeddingDimension: 2))

        func releaseMemory() async {}

        func faces(in uid: PhotoUID) async throws -> [DetectedFace]? {
            try await Self.duringAnalysis?()
            switch uid.nodeID {
            case "missing": return nil
            case "failing": throw Failure()
            default:
                return [
                    DetectedFace(
                        box: try MLNormalizedRect(x: 0, y: 0, width: 0.5, height: 0.5), quality: 1, vector: [1, 0])
                ]
            }
        }
    }

    private func uid(_ node: String) -> PhotoUID { PhotoUID(volumeID: "volume", nodeID: node) }

    private func withPass(_ body: (FacePass, SQLiteFaceStore) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("face-pass-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(
            SQLiteFaceStore(
                url: directory.appendingPathComponent(SQLiteFaceStore.databaseFileName), accountIdentifier: "account",
                cipher: TestDerivedCipher(key: 0x5A)))
        defer { store.close() }
        try await body(FacePass(store: store, analyzer: Analyzer()), store)
    }

    @Test func aMissingOrFailingPhotoIsTriedOncePerPrepareAndNeverBlocksTheOthers() async throws {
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
    }

    @Test func aStoppedOrCancelledStepKeepsItsPhotos() async throws {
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
            let checks = Atomic(0)
            // Changing the queue at the final membership check must invalidate the entire staged batch.
            let hasMore = try await pass.runStep(
                maximumPhotos: 2,
                isCurrent: {
                    if checks.wrappingAdd(1, ordering: .relaxed).newValue == 3 {
                        try? await pass.prepare(library: [b, a])
                    }
                    return true
                }
            ) { true }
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
            #expect(try store.faces(of: source).isEmpty)
            #expect(try store.visiblePhotos(of: target, in: Set(library)) == Set(library))
        }
    }
}
