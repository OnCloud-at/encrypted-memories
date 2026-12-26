import Foundation
import PhotosCore
import SQLite3
import Testing

@testable import MLSearchCore

@Suite struct SmartCollectionStoreTests {
    /// Unknown, in progress and complete are three different answers, and a store that cannot answer throws.
    @Test func aCollectionHoldsThePhotosWithAStoredResultAndSaysWhetherMoreCanCome() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "smart-collections-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try #require(
            SQLiteMLDerivedPipelineStore(
                url: root.appendingPathComponent(SQLiteMLDerivedPipelineStore.databaseFileName),
                cipher: TestDerivedCipher(key: 7)))
        let documents = try makeArtifact(stage: SmartCollectionID.documents.stageID.rawValue, revision: "revision1")
        let animals = try makeArtifact(stage: SmartCollectionID.pets.stageID.rawValue, revision: "revision1")
        let key = try makeKey(account: "account", artifacts: [documents, animals])
        func results(_ artifact: MLDerivedArtifactIdentity) throws -> MLDerivedStageResults? {
            try store.stageResults(for: artifact, accountIdentifier: "account")
        }
        #expect(try results(documents) == nil)

        let receipt = try MLPipelineAssetRevision(uid: PhotoUID(volumeID: "v", nodeID: "receipt"), sourceRevision: "1")
        let beach = try MLPipelineAssetRevision(uid: PhotoUID(volumeID: "v", nodeID: "beach"), sourceRevision: "1")
        #expect(store.enqueue([receipt, beach], for: key))
        #expect(try results(documents) == MLDerivedStageResults(uids: [], isComplete: false))

        func commit(_ asset: MLPipelineAssetRevision, _ outcome: MLPipelineStageOutcome) {
            let item = MLDerivedPipelineWorkItem(asset: asset, artifact: documents)
            #expect(store.commit([.init(workItem: item, outcome: outcome)], for: key, now: .now))
        }
        commit(receipt, .completed(.init(payload: Data([1]))))
        #expect(try results(documents) == MLDerivedStageResults(uids: [receipt.uid], isComplete: false))
        commit(beach, .completedEmpty)
        #expect(try results(documents) == MLDerivedStageResults(uids: [receipt.uid], isComplete: true))
        #expect(try results(animals) == MLDerivedStageResults(uids: [], isComplete: false))
        // Another account and a newer analysis revision start without these results.
        #expect(store.enqueue([beach], for: try makeKey(account: "other", artifacts: [documents])))
        #expect(
            try store.stageResults(for: documents, accountIdentifier: "other")
                == MLDerivedStageResults(uids: [], isComplete: false))
        #expect(
            try results(makeArtifact(stage: SmartCollectionID.documents.stageID.rawValue, revision: "revision2")) == nil
        )

        store.close()
        #expect(throws: MLDerivedPipelineStoreError.storageUnavailable) { try results(documents) }
    }

    /// The document page stage reads the words of an earlier pass and must tell "no text" from "not read yet".
    @Test func theWordCountOfAPhotoIsKnownOnceItsTextStageEnded() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("word-count-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try #require(
            SQLiteMLDerivedPipelineStore(
                url: root.appendingPathComponent(SQLiteMLDerivedPipelineStore.databaseFileName),
                cipher: TestDerivedCipher(key: 7)))
        let text = try makeArtifact(stage: "structured-document", revision: "revision1")
        let key = try makeKey(account: "account", artifacts: [text])
        let photo = try MLPipelineAssetRevision(uid: PhotoUID(volumeID: "v", nodeID: "letter"), sourceRevision: "1")
        func words(account: String = "account") throws -> Int? {
            try store.wordCount(for: photo.uid, artifact: text, accountIdentifier: account)
        }
        func commit(_ outcome: MLPipelineStageOutcome) {
            #expect(
                store.commit(
                    [.init(workItem: .init(asset: photo, artifact: text), outcome: outcome)], for: key, now: .now))
        }
        #expect(store.enqueue([photo], for: key))
        #expect(try words() == nil)
        commit(.skipped(.sourceUnavailable))
        var db: OpaquePointer?
        let url = root.appendingPathComponent(SQLiteMLDerivedPipelineStore.databaseFileName)
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        // Earlier versions stored the same reason for a temporary and a lasting refusal.
        try #require(
            sqlite3_exec(db, "UPDATE ml_derived_work SET terminal_reason='sourceUnavailable'", nil, nil, nil)
                == SQLITE_OK)
        #expect(store.enqueue([photo], for: key))
        #expect(try words() == nil, "the ambiguous skip gets one more chance")
        #expect(try store.nextWorkBatch(for: key, limit: 1, now: .now).first?.asset == photo)
        commit(.skipped(.sourceUnavailable))
        #expect(store.enqueue([photo], for: key))
        #expect(try words() == 0, "a lasting refusal stays settled")
        commit(.retryableFailure(reason: .analysisFailed, retryAfter: nil))
        #expect(try words() == nil, "another attempt follows")
        commit(.permanentInputFailure(reason: .analysisFailed))
        #expect(try words() == 0, "no attempt follows, so nothing waits for this text")
        commit(.completed(.init(payload: Data([1]), normalizedSearchTokens: ["dear", "sir"])))
        #expect(try words() == 2)
        #expect(store.enqueue([photo], for: try makeKey(account: "other", artifacts: [text])))
        #expect(try words(account: "other") == nil, "the words of another account say nothing")
        store.close()
        #expect(throws: MLDerivedPipelineStoreError.storageUnavailable) { try words() }
    }
}
