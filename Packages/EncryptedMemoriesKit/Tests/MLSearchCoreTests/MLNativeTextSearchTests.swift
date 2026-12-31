import Foundation
import PhotosCore
import Testing

@testable import MLSearchCore

@Suite struct MLNativeTextSearchTests {
    @Test func normalizationIsDeterministicForGermanAndEnglishText() {
        #expect(
            MLTextIndexNormalizer.tokens(in: "Grüße, STRASSE! Café １２３") == [
                "grusse", "strasse", "cafe", "123",
            ])
        #expect(MLTextIndexNormalizer.tokens(in: ["Hello hello", "WÖRLD"]) == ["hello", "world"])
    }

    @Test func capabilityConfigurationKeepsIndependentScopes() throws {
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: capabilitySnapshot(kinds: [.textRecognition, .barcodeDetection])
        )
        #expect(configuration.availableBackends == [.recognizedText, .barcodePayload])
        #expect(configuration.key(for: .text)?.artifacts.count == 1)
        #expect(configuration.key(for: .barcodes)?.artifacts.count == 1)
        #expect(configuration.key(for: .documents) == nil)
        #expect(configuration.key(for: .semantic) == nil)
        #expect(MLSearchScopePolicy.availableScopes(for: configuration.availableBackends) == [.all, .text])
        #expect(MLSearchScopePolicy.availableScopes(for: [.semantic]) == [.all])
        #expect(MLSearchScopePolicy.availableScopes(for: []).isEmpty)
    }

    @Test func structuredDocumentsActivateOnlyWhenTheRuntimeSupportsThem() throws {
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: capabilitySnapshot(kinds: [
                .textRecognition,
                .imageClassification,
                .documentRecognition,
                .barcodeDetection,
            ])
        )
        #expect(
            configuration.availableBackends == [
                .recognizedText,
                .documentText,
                .barcodePayload,
            ])
        #expect(configuration.key(for: .text)?.artifacts.count == 2)
        #expect(configuration.key(for: .documents)?.artifacts.count == 1)
        #expect(configuration.executionKey.artifacts.count == 4)
        #expect(configuration.smartCollections == [.documents], "no collection without an animal analysis")
        #expect(configuration.artifact(for: .documents)?.schemaEpoch == 2)
        let withoutDocumentText = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: capabilitySnapshot(kinds: [.textRecognition, .imageClassification]))
        #expect(withoutDocumentText.smartCollections.isEmpty, "nothing would tell its words")
        let withoutClassification = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: capabilitySnapshot(kinds: [.documentRecognition]))
        #expect(withoutClassification.smartCollections.isEmpty, "text alone is not enough")

        let fullRuntime = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: capabilitySnapshot(kinds: Set(MLNativeAnalysisKind.allCases)))
        #expect(fullRuntime.executionKey.artifacts.count == 5)
        #expect(fullRuntime.availableBackends == [.recognizedText, .documentText, .barcodePayload])
        #expect(fullRuntime.smartCollections == SmartCollectionID.allCases)
    }

    @Test func activeConfigurationExcludesAvailableNonIndexedCapabilities() throws {
        let snapshot = MLNativeAnalysisCapabilitySnapshot(
            providerIdentifier: "apple.vision",
            sdkIdentifier: "test",
            capabilities: [
                capability(.textRecognition, mode: .indexed),
                capability(.humanDetection, mode: .onDemand),
                capability(.imageClassification, mode: .temporalOrPairwise),
                capability(.animalRecognition, mode: .unsupported),
            ]
        )

        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: snapshot
        )

        #expect(configuration.executionKey.artifacts.count == 1)
        #expect(
            configuration.executionKey.artifacts.first?.producer
                == .native(
                    providerIdentifier: "apple.vision",
                    kind: .textRecognition,
                    requestRevision: "revision1"
                ))
    }

    @Test func runtimeVocabularyChangesOnlyTheAffectedArtifactIdentity() throws {
        func snapshot(
            languages: [String], symbologies: [String], documentRevision: String = "r1"
        ) -> MLNativeAnalysisCapabilitySnapshot {
            MLNativeAnalysisCapabilitySnapshot(
                providerIdentifier: "apple.vision",
                sdkIdentifier: "test",
                capabilities: [
                    MLNativeAnalysisCapability(
                        kind: .textRecognition,
                        implementationIdentifier: "RecognizeTextRequest",
                        availability: .available,
                        selectedRevision: "revision3",
                        supportedRevisions: ["revision3"],
                        supportedLanguages: languages
                    ),
                    capability(.animalRecognition, mode: .indexed),
                    capability(.imageClassification, mode: .indexed),
                    MLNativeAnalysisCapability(
                        kind: .documentRecognition, implementationIdentifier: "RecognizeDocumentsRequest",
                        availability: .available, selectedRevision: documentRevision,
                        supportedRevisions: [documentRevision]),
                    MLNativeAnalysisCapability(
                        kind: .barcodeDetection,
                        implementationIdentifier: "DetectBarcodesRequest",
                        availability: .available,
                        selectedRevision: "revision4",
                        supportedRevisions: ["revision4"],
                        supportedSymbologies: symbologies
                    ),
                ]
            )
        }
        func artifact(
            _ kind: MLNativeAnalysisKind,
            in configuration: MLNativeSearchConfiguration
        ) -> MLDerivedArtifactIdentity? {
            configuration.executionKey.artifacts.first { artifact in
                guard case .native(_, let candidate, _) = artifact.producer else { return false }
                return candidate == kind
            }
        }

        let baseline = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: snapshot(languages: ["en-US", "de-DE"], symbologies: ["qr"])
        )
        let reordered = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: snapshot(languages: ["de-DE", "en-US"], symbologies: ["qr"])
        )
        let expanded = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: snapshot(languages: ["de-DE", "en-US", "fr-FR"], symbologies: ["qr"])
        )

        let updated = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: snapshot(languages: ["en-US", "de-DE"], symbologies: ["qr"], documentRevision: "r2"))
        #expect(baseline.artifact(for: .documents) != updated.artifact(for: .documents))
        #expect(baseline.artifact(for: .pets) == updated.artifact(for: .pets))
        #expect(baseline.artifact(for: .documents) == expanded.artifact(for: .documents))
        #expect(artifact(.textRecognition, in: baseline) == artifact(.textRecognition, in: reordered))
        #expect(artifact(.textRecognition, in: baseline) != artifact(.textRecognition, in: expanded))
        #expect(artifact(.barcodeDetection, in: baseline) == artifact(.barcodeDetection, in: expanded))
    }

    @Test func nativeRuntimeIndexesAndSearchesWithoutMixingScopes() async throws {
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: capabilitySnapshot(kinds: [.textRecognition, .barcodeDetection])
        )
        let runtime = MLNativeSearchRuntime(
            configuration: configuration,
            store: InMemoryMLDerivedPipelineStore(),
            executor: NativeTextTestExecutor()
        )
        let asset = try MLPipelineAssetRevision(
            uid: PhotoUID(volumeID: "volume", nodeID: "photo"),
            sourceRevision: "photo"
        )
        let outcome = await indexAll(runtime, [asset], generation: 1)
        #expect(outcome.reason == .drained)
        #expect(await runtime.search("Grüße", scope: .text, limit: 10) == [asset.uid])
        #expect(await runtime.search("qr-42", scope: .barcodes, limit: 10) == [asset.uid])
        #expect(await runtime.search("qr-42", scope: .text, limit: 10).isEmpty)
    }

    @Test func nativeRuntimeIndexesStructuredDocumentsWithoutASemanticModel() async throws {
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: capabilitySnapshot(kinds: [
                .textRecognition,
                .documentRecognition,
                .barcodeDetection,
            ])
        )
        let runtime = MLNativeSearchRuntime(
            configuration: configuration,
            store: InMemoryMLDerivedPipelineStore(),
            executor: NativeTextTestExecutor()
        )
        let asset = try MLPipelineAssetRevision(uid: uid("document"), sourceRevision: "document-v1")

        #expect(await indexAll(runtime, [asset], generation: 1).reason == .drained)
        #expect(await runtime.search("rechnung", scope: .documents, limit: 10) == [asset.uid])
        #expect(await runtime.search("rechnung", scope: .text, limit: 10) == [asset.uid])
        #expect(await runtime.search("rechnung", scope: .barcodes, limit: 10).isEmpty)
        #expect(await runtime.progress().total == 3)
    }

    @Test func libraryChangeSubmitsOnlyNewAssetsAndRemovesDeletedOnes() async throws {
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: capabilitySnapshot(kinds: [.textRecognition, .barcodeDetection])
        )
        let store = InMemoryMLDerivedPipelineStore()
        let runtime = MLNativeSearchRuntime(
            configuration: configuration,
            store: store,
            executor: NativeTextTestExecutor()
        )
        let retained = try MLPipelineAssetRevision(uid: uid("retained"), sourceRevision: "retained")
        let deleted = try MLPipelineAssetRevision(uid: uid("deleted"), sourceRevision: "deleted")

        let older = try makeArtifact(stage: "recognized-text", revision: "previous-revision")
        let olderKey = try makeKey(account: "account", artifacts: [older])
        try #require(store.enqueue([deleted], for: olderKey))
        let failed = await InMemoryMLDerivedPipelineStore.$enqueueFails.withValue(true) {
            await indexAll(runtime, [], generation: 0)
        }
        #expect(failed.reason == .storageFailure)
        #expect(try store.progress(for: olderKey).total == 1)
        #expect(await indexAll(runtime, [], generation: 0).reason == .drained)
        #expect(try store.progress(for: olderKey).total == 0)

        #expect(await indexAll(runtime, [retained, deleted], generation: 1).reason == .drained)
        #expect(Set(await runtime.search("grusse", scope: .text, limit: 10)) == [retained.uid, deleted.uid])

        #expect(await indexAll(runtime, [retained], generation: 2).reason == .drained)
        #expect(await runtime.search("grusse", scope: .text, limit: 10) == [retained.uid])
        #expect(await runtime.progress().total == 2)
        #expect(store.enqueuedAssetCount == 3, "a deletion submits nothing")

        #expect(await indexAll(runtime, [retained, deleted], generation: 3).reason == .drained)
        #expect(Set(await runtime.search("grusse", scope: .text, limit: 10)) == [retained.uid, deleted.uid])
        #expect(store.enqueuedAssetCount == 4, "a restored photo is indexed again without the rest of the library")
    }

    @Test func completedPassRevalidatesAuthorityBeforeRemovingStoredAssets() async throws {
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: capabilitySnapshot(kinds: [.textRecognition])
        )
        let runtime = MLNativeSearchRuntime(
            configuration: configuration,
            store: InMemoryMLDerivedPipelineStore(),
            executor: NativeTextTestExecutor()
        )
        let retained = try MLPipelineAssetRevision(uid: uid("retained"), sourceRevision: "retained")
        let removed = try MLPipelineAssetRevision(uid: uid("removed"), sourceRevision: "removed")
        _ = await indexAll(runtime, [retained, removed], generation: 1)

        let fenced = await runtime.indexQuantum(
            assets: [retained],
            libraryGeneration: 2,
            allowsDestructiveReconciliation: true,
            destructiveReconciliationIsAuthorized: { false },
            maximumAssets: 8,
            maximumConcurrentAssets: 1,
            shouldContinue: { true },
            observer: MLDerivedPipelineObserver()
        )
        #expect(fenced.reason == .drained)
        #expect(Set(await runtime.search("grusse", scope: .text, limit: 10)) == [retained.uid, removed.uid])

        let authoritative = await runtime.indexQuantum(
            assets: [retained],
            libraryGeneration: 3,
            allowsDestructiveReconciliation: true,
            destructiveReconciliationIsAuthorized: { true },
            maximumAssets: 8,
            maximumConcurrentAssets: 1,
            shouldContinue: { true },
            observer: MLDerivedPipelineObserver()
        )
        #expect(authoritative.reason == .drained)
        #expect(await runtime.search("grusse", scope: .text, limit: 10) == [retained.uid])
    }

    @Test func completedPassWithoutDestructiveAllowanceKeepsStoredAssets() async throws {
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: capabilitySnapshot(kinds: [.textRecognition])
        )
        let runtime = MLNativeSearchRuntime(
            configuration: configuration,
            store: InMemoryMLDerivedPipelineStore(),
            executor: NativeTextTestExecutor()
        )
        let retained = try MLPipelineAssetRevision(uid: uid("retained"), sourceRevision: "retained")
        let removed = try MLPipelineAssetRevision(uid: uid("removed"), sourceRevision: "removed")
        _ = await indexAll(runtime, [retained, removed], generation: 1)

        let outcome = await runtime.indexQuantum(
            assets: [retained],
            libraryGeneration: 2,
            allowsDestructiveReconciliation: false,
            destructiveReconciliationIsAuthorized: { true },
            maximumAssets: 8,
            maximumConcurrentAssets: 1,
            shouldContinue: { true },
            observer: MLDerivedPipelineObserver()
        )
        #expect(outcome.reason == .drained)
        #expect(Set(await runtime.search("grusse", scope: .text, limit: 10)) == [retained.uid, removed.uid])
    }

    @Test func nativeRuntimeClampsConcurrencyPerQuantumWithoutCreatingUnboundedWork() async throws {
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "account",
            capabilitySnapshot: capabilitySnapshot(kinds: [.textRecognition])
        )
        let executor = NativeConcurrencyExecutor()
        let runtime = MLNativeSearchRuntime(
            configuration: configuration,
            store: InMemoryMLDerivedPipelineStore(),
            executor: executor,
            runnerConfiguration: .init(
                chunkSize: 32,
                maximumConcurrentDerivedAssets: 3
            )
        )
        let assets = try (0..<32).map {
            try MLPipelineAssetRevision(uid: uid("bounded-\($0)"), sourceRevision: "source-\($0)")
        }

        let first = await runtime.indexQuantum(
            assets: assets,
            libraryGeneration: 1,
            allowsDestructiveReconciliation: true,
            destructiveReconciliationIsAuthorized: { true },
            maximumAssets: 8,
            maximumConcurrentAssets: 1,
            shouldContinue: { true },
            observer: MLDerivedPipelineObserver()
        )
        #expect(first.reason == .workQuantumCompleted)
        #expect(first.progress.completed == 8)
        #expect(await executor.maximumObserved == 1)
        #expect(await executor.executionCount == 8)
        #expect(await runtime.maximumConcurrentAssets() == 3)

        await executor.resetMeasurements()
        let second = await runtime.indexQuantum(
            assets: assets,
            libraryGeneration: 1,
            allowsDestructiveReconciliation: true,
            destructiveReconciliationIsAuthorized: { true },
            maximumAssets: 9,
            maximumConcurrentAssets: 3,
            shouldContinue: { true },
            observer: MLDerivedPipelineObserver()
        )
        #expect(second.reason == .workQuantumCompleted)
        #expect(second.progress.completed == 17)
        #expect(await executor.maximumObserved == 3)
        #expect(await executor.executionCount == 9)
    }

    @Test func rankFusionNeverCombinesRawScoresAndIsStable() {
        let a = uid("a")
        let b = uid("b")
        let c = uid("c")
        #expect(MLSearchRankFusion.interleaved([[a, b], [c, a]], limit: 10) == [a, c, b])
        #expect(MLSearchRankFusion.interleaved([[a, b], [c]], limit: 2) == [a, c])
    }

    /// One unlimited, authorized pass, as the lifecycle runs it for a library generation.
    private func indexAll(
        _ runtime: MLNativeSearchRuntime,
        _ assets: [MLPipelineAssetRevision],
        generation: UInt64
    ) async -> MLDerivedPipelinePassOutcome {
        await runtime.indexQuantum(
            assets: assets,
            libraryGeneration: generation,
            allowsDestructiveReconciliation: true,
            destructiveReconciliationIsAuthorized: { true },
            maximumAssets: .max,
            maximumConcurrentAssets: 1,
            shouldContinue: { true },
            observer: MLDerivedPipelineObserver()
        )
    }

    private func capability(
        _ kind: MLNativeAnalysisKind,
        mode: MLNativeAnalysisExecutionMode
    ) -> MLNativeAnalysisCapability {
        MLNativeAnalysisCapability(
            kind: kind,
            implementationIdentifier: "apple.vision.\(kind.rawValue)",
            executionMode: mode,
            availability: .available,
            selectedRevision: "revision1",
            supportedRevisions: ["revision1"]
        )
    }

    private func uid(_ value: String) -> PhotoUID {
        PhotoUID(volumeID: "volume", nodeID: value)
    }
}

private actor NativeTextTestExecutor: MLDerivedPipelineExecutor {
    func execute(_ plan: MLAssetAnalysisPlan) async -> [MLPipelineStageResult] {
        plan.workItems.map { item in
            let text =
                switch item.artifact.output {
                case .recognizedText: "Grüße aus Wien"
                case .structuredDocument: "Rechnung aus Wien"
                default: "QR-42"
                }
            return MLPipelineStageResult(
                workItem: item,
                outcome: .completed(
                    MLDerivedPipelineOutput(
                        payload: Data(text.utf8),
                        normalizedSearchTokens: MLTextIndexNormalizer.tokens(in: text)
                    ))
            )
        }
    }
}

private actor NativeConcurrencyExecutor: MLDerivedPipelineExecutor {
    private var active = 0
    private(set) var maximumObserved = 0
    private(set) var executionCount = 0

    func execute(_ plan: MLAssetAnalysisPlan) async -> [MLPipelineStageResult] {
        active += 1
        maximumObserved = max(maximumObserved, active)
        executionCount += 1
        try? await Task.sleep(for: .milliseconds(2))
        active -= 1
        return plan.workItems.map {
            MLPipelineStageResult(
                workItem: $0,
                outcome: .completed(.init(payload: Data("ok".utf8)))
            )
        }
    }

    func resetMeasurements() {
        active = 0
        maximumObserved = 0
        executionCount = 0
    }
}

func capabilitySnapshot(kinds: Set<MLNativeAnalysisKind>) -> MLNativeAnalysisCapabilitySnapshot {
    MLNativeAnalysisCapabilitySnapshot(
        providerIdentifier: "apple.vision",
        sdkIdentifier: "test",
        capabilities: kinds.map {
            MLNativeAnalysisCapability(
                kind: $0,
                implementationIdentifier: "apple.vision.\($0.rawValue)",
                availability: .available,
                selectedRevision: "revision1",
                supportedRevisions: ["revision1"]
            )
        }
    )
}
