import Foundation
import MLSearchAppleAdapter
import MLSearchCore
import PhotosCore

#if DEBUG
    /// Smart Search that is on and has analysed the fixture library: `pets` are cats, and no photo is a document. The
    /// lifecycle is the shipping one; it has no model and reads no photo. Debug builds only.
    struct MobileFixtureSmartSearch: MLNativeSearchServing {
        private struct NoModel: Error {}
        private struct State: MLSmartSearchStateStore {
            let recognizesFaces: Bool
            func load() -> MLSmartSearchPersistentState? {
                .init(
                    // The update offers Smart Search. A fixture with people has it on already.
                    isEnabled: recognizesFaces
                        || !ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesIntroductionUpdate"),
                    faceRecognitionEnabled: recognizesFaces)
            }
            func save(_ state: MLSmartSearchPersistentState) {}
            func clear() {}
        }
        private struct NoSemanticSearch: MLIndexStoreProvider, MLSmartSearchRuntimeProvider {
            func openStore() -> (any MLIndexStore)? { nil }
            func closeStore() {}
            func makeSession(
                model: MLInstalledModel, store: any MLIndexStore,
                shouldContinueIndexing: @escaping @Sendable () -> Bool
            ) async throws -> any MLSmartSearchSession { throw NoModel() }
        }

        private let pets: Set<PhotoUID>
        private var finished: MLDerivedPipelineProgress {
            MLDerivedPipelineProgress(
                total: 1, completed: 1, skipped: 0, permanentFailure: 0, retryPending: 0, generation: 1)
        }

        @MainActor static func makeController(
            directory: URL, pets: [PhotoItem], portraits: [PhotoUID]
        ) -> MLSmartSearchController {
            let search = MobileFixtureSmartSearch(pets: Set(pets.map(\.uid)))
            let layout = MLModelInstallLayout(rootDirectory: directory.appendingPathComponent("smart-search"))
            let installer = MLModelInstaller(layout: layout, transport: URLSessionMLModelArtifactTransport())
            let count = FixturePortrait.count
            let groups = (0..<count).map { offset in
                stride(from: offset, to: portraits.count, by: count).map { portraits[$0] }
            }
            let faces: FaceIndex? =
                portraits.isEmpty ? nil : .fixture(layout: layout, installer: installer, groups: groups)
            return MLSmartSearchController(
                lifecycle: MLSmartSearchLifecycle(
                    dependencies: .init(
                        catalog: .init(entries: []), layout: layout, stateStore: State(recognizesFaces: faces != nil),
                        installer: installer,
                        storeProvider: NoSemanticSearch(), runtimeProvider: NoSemanticSearch(),
                        assetsProvider: { .authoritative(portraits) },
                        nativeSearchFactory: { search },
                        governor: MLAlwaysPermitsIndexing(), allowsDeveloperModels: false, faces: faces)))
        }

        func availableBackends() -> Set<MLSearchBackend> { [] }
        func smartCollections() -> [SmartCollectionID] {
            // Smart Search is on at first sign-in, before the first collection has appeared.
            if ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesIntroductionFirstSignIn") { return [] }
            return SmartCollectionID.allCases
        }
        func smartCollectionResults(for id: SmartCollectionID) -> MLDerivedStageResults? {
            MLDerivedStageResults(uids: id == .pets ? pets : [], isComplete: true)
        }
        func indexQuantum(
            assets: [MLPipelineAssetRevision], libraryGeneration: UInt64, allowsDestructiveReconciliation: Bool,
            destructiveReconciliationIsAuthorized: @escaping @Sendable () async -> Bool, maximumAssets: Int,
            maximumConcurrentAssets: Int, shouldContinue: @escaping @Sendable () -> Bool,
            observer: MLDerivedPipelineObserver
        ) -> MLDerivedPipelinePassOutcome {
            MLDerivedPipelinePassOutcome(reason: .drained, progress: finished)
        }
        func search(_ text: String, scope: MLSearchScope, limit: Int) -> [PhotoUID] { [] }
        func progress() -> MLDerivedPipelineProgress { finished }
        func purge() {}
        func shutdown() {}
    }
#endif
