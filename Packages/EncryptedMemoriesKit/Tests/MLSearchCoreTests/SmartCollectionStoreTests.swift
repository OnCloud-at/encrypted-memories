import Foundation
import PhotosCore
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
}
