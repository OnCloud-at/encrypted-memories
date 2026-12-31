import CoreGraphics
import CoreImage
import CoreText
import Foundation
import MLSearchCore
import PhotosCore
import Synchronization
import Testing
import Vision

@testable import MLSearchAppleAdapter

@Suite struct AppleVisionPipelineExecutorTests {
    @Test func realVisionRequestAcceptsSupportedRevisionAndRejectsUnknownRevision() async throws {
        let revision = try #require(GenerateImageFeaturePrintRequest.supportedRevisions.last)
        let executor = AppleVisionPipelineExecutor(
            imageSource: CountingVisionImageSource(outcome: .image(try sourceImage()))
        )
        let supported = await executor.execute(
            try makePlan(kinds: [.imageFeaturePrint], revisions: [.imageFeaturePrint: String(describing: revision)])
        )
        let unsupported = await executor.execute(
            try makePlan(kinds: [.imageFeaturePrint], revisions: [.imageFeaturePrint: "unsupported-revision"])
        )
        #expect(try #require(supported.first).outcome != .skipped(.unsupportedCapability))
        #expect(try #require(unsupported.first).outcome == .skipped(.unsupportedCapability))
    }

    @Test func backgroundUnavailableStagesStayPendingInsteadOfBecomingUnsupported() async throws {
        struct OtherError: Error {}
        let cases: [(any Error, MLPipelineStageOutcome)] = [
            (AppleVisionComputePolicy.UnavailableInBackground(), .suspended(.resourcePolicy)),
            (MLAnalysisContractError.nativeKindMismatch, .permanentInputFailure(reason: .invalidArtifactContract)),
            (OtherError(), .retryableFailure(reason: .analysisFailed, retryAfter: nil)),
            (AppleVisionExecutorError.unsupportedRevision, .retryableFailure(reason: .analysisFailed, retryAfter: nil)),
        ]
        let source = CountingVisionImageSource(outcome: .image(try sourceImage()))
        for (error, expected) in cases {
            var kinds: [MLNativeAnalysisKind] = [.textRecognition, .documentRecognition, .barcodeDetection]
            let checksDocumentPage = expected == .suspended(.resourcePolicy)
            if checksDocumentPage { kinds.append(.imageClassification) }
            let plan = try makePlan(kinds: kinds, documentPage: checksDocumentPage)
            let executor = AppleVisionPipelineExecutor(imageSource: source, analyze: { _, _ in throw error })
            let results = await executor.execute(plan)
            #expect(results.count == plan.workItems.count)
            for result in results { #expect(result.outcome == expected) }
        }
        try await checkInterruptedDocumentPage(allPages: false)
        try await checkInterruptedDocumentPage(allPages: true)
    }

    private func checkInterruptedDocumentPage(allPages: Bool) async throws {
        let capabilities = MLNativeAnalysisCapabilitySnapshot(
            providerIdentifier: "apple.vision", sdkIdentifier: "fixture",
            capabilities: [MLNativeAnalysisKind.documentRecognition, .imageClassification].map {
                .init(
                    kind: $0, implementationIdentifier: $0.rawValue, availability: .available,
                    selectedRevision: "revision1", supportedRevisions: ["revision1"])
            })
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "fixture", capabilitySnapshot: capabilities)
        let key = configuration.executionKey
        let text = try #require(key.artifacts.first { configuration.backendsByArtifact[$0] == .documentText })
        let documents = try #require(key.artifacts.first { $0.stageID == SmartCollectionID.documents.stageID })
        let assets = try ["a", "b"].map {
            try MLPipelineAssetRevision(uid: PhotoUID(volumeID: "volume", nodeID: $0), sourceRevision: "photo")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = MLSearchKeyDerivation.localDerivedDataKeys(accountUID: "fixture", keyPassword: "fixture")
        let store = try #require(
            SQLiteMLDerivedPipelineStore(
                url: root.appendingPathComponent("derived.sqlite"), cipher: CryptoKitMLDerivedDataCipher(keys: keys)))
        defer { store.close() }
        try #require(store.enqueue(assets, for: key))
        let words = (0..<8).map { "word\($0)" }
        try #require(
            store.commit(
                assets.map {
                    .init(
                        workItem: .init(asset: $0, artifact: text),
                        outcome: .completed(.init(payload: Data(), normalizedSearchTokens: words)))
                }, for: key, now: .distantPast))

        if !allPages {
            try #require(
                store.commit(
                    [
                        .init(
                            workItem: .init(asset: assets[1], artifact: documents),
                            outcome: .deferred(reason: .sourceNotResident, retryAfter: .distantPast))
                    ],
                    for: key, now: .distantPast))
        }

        let attempts = Mutex(0)
        let windowExpired = Mutex(false)
        let executor = AppleVisionPipelineExecutor(
            imageSource: CountingVisionImageSource(outcome: .image(try sourceImage())),
            resultAnalyzer: { _, contexts in
                guard let context = contexts[.imageClassification] else {
                    Issue.record("The settled document text must not be reprocessed")
                    return [:]
                }
                let attempt = attempts.withLock { count in
                    count += 1
                    return count
                }
                if attempt == 1 { return [.imageClassification: .suspended(.resourcePolicy)] }
                if attempt <= (allPages ? 5 : 3) {
                    // A slow first page can use up the work window before Vision reports the cancellation.
                    if !allPages { windowExpired.withLock { $0 = true } }
                    return [.imageClassification: .suspended(.requestCancelled)]
                }
                guard
                    let artifact = try? MLNativeClassificationArtifact(
                        context: context, classifications: [.init(identifier: "printed_page", confidence: 0.9)]),
                    let payload = try? JSONEncoder().encode(artifact)
                else {
                    Issue.record("Could not encode the document classifier result")
                    return [:]
                }
                return [.imageClassification: .completed(.init(payload: payload))]
            },
            storedWords: { try store.wordCount(for: $0, artifact: text, accountIdentifier: key.accountIdentifier) })
        let runtime = MLNativeSearchRuntime(
            configuration: configuration, store: store, executor: executor,
            runnerConfiguration: .init(chunkSize: 2, retryDelay: 120, maximumConcurrentDerivedAssets: 1))
        func quantum(maximumAssets: Int = 2) async -> MLDerivedPipelinePassOutcome {
            windowExpired.withLock { $0 = false }
            return await runtime.indexQuantum(
                assets: assets, libraryGeneration: 1, allowsDestructiveReconciliation: true,
                destructiveReconciliationIsAuthorized: { true }, maximumAssets: maximumAssets,
                maximumConcurrentAssets: 1,
                shouldContinue: { windowExpired.withLock { !$0 } }, observer: .init())
        }
        let policy = await quantum()
        #expect(policy.reason == .policySuspended && policy.progress.retryPending == (allPages ? 0 : 1))
        let first = await quantum()
        #expect(first.reason == .inputReleased && first.progress.retryPending == (allPages ? 0 : 1))
        let second = await quantum(maximumAssets: allPages ? 2 : 1)
        if allPages { #expect(await quantum().reason == .retryPending) }
        let waiting = await quantum()
        #expect(waiting.reason == .retryPending && !waiting.progress.isComplete)
        #expect(second.progress.retryPending == (allPages ? 1 : 2))
        #expect(second.reason == (allPages ? .inputReleased : .workQuantumCompleted))
        #expect(waiting.progress.retryPending == (allPages ? 2 : 1))
        let hits = try store.stageResults(for: documents, accountIdentifier: key.accountIdentifier)
        #expect(hits?.uids ?? [] == (allPages ? [] : [assets[1].uid]))
        #expect(store.search(normalizedTokens: ["word0"], in: key, limit: 2).count == 2)

        let eligible = try store.nextWorkBatch(for: key, limit: 2, now: .distantFuture)
        #expect(eligible.map(\.attempts) == (allPages ? [0, 0] : [0]))
        let completed = await MLIndexRunner.runDerivedPass(
            key: key, store: store, executor: executor, now: { .distantFuture })
        #expect(completed.reason == .drained && completed.progress.isComplete)
        #expect(
            try store.stageResults(for: documents, accountIdentifier: key.accountIdentifier)?.uids
                == Set(assets.map(\.uid)))
    }

    @Test func missingOutputCompletesOnlyThatStageAsEmpty() async throws {
        let executor = AppleVisionPipelineExecutor(
            imageSource: CountingVisionImageSource(outcome: .image(try sourceImage()))
        ) { _, contexts in
            guard contexts[.textRecognition] != nil else { return [:] }
            return [
                .textRecognition: MLDerivedPipelineOutput(
                    payload: Data("text".utf8),
                    normalizedSearchTokens: ["text"]
                )
            ]
        }
        let results = await executor.execute(try makePlan(kinds: [.textRecognition, .barcodeDetection]))
        #expect(results.count == 2)
        #expect(results.contains { if case .completed = $0.outcome { true } else { false } })
        #expect(results.contains { $0.outcome == .completedEmpty })
    }

    @Test(
        arguments: [
            (30, [:], false),
            (7, ["receipt": 0.90], false),
            (8, ["receipt": 0.20], true),
            (12, ["printed_page": 0.19], false),
            (28, ["document": 0.70, "sign": 0.63], false),
            (16, ["handwriting": 0.60, "chalkboard": 0.40], true),
            (23, ["document": 0.88, "screenshot": 0.88], true),
        ] as [(Int, [String: Float], Bool)])
    func aDocumentHasReadableTextAndAConfidenceLead(
        words: Int, scores: [String: Float], isDocument: Bool
    ) async throws {
        let outcome = try await documentPageOutcome(storedWords: words, scores: scores)
        guard isDocument else {
            #expect(outcome == .completedEmpty)
            return
        }
        guard case .completed(let output) = outcome else {
            Issue.record("not stored: \(outcome)")
            return
        }
        #expect(output.normalizedSearchTokens.isEmpty, "document membership does not add search tokens")
        let artifact = try JSONDecoder().decode(MLNativeClassificationArtifact.self, from: output.payload)
        #expect(
            Dictionary(uniqueKeysWithValues: artifact.classifications.map { ($0.identifier, $0.confidence) }) == scores)
    }

    @Test func aDocumentPageWaitsForItsTextOnlyWhileMoreAttemptsFollow() async throws {
        #expect(
            try await documentPageOutcome(storedWords: nil, scores: ["receipt": 0.80])
                == .deferred(reason: .dependencyNotSettled, retryAfter: nil))
        for (text, waits) in [
            (AppleVisionPipelineExecutor.ArtifactAnalysisResult.retryableFailure(.analysisFailed), true),
            (.permanentFailure(.analysisFailed), false), (.completedEmpty, false),
        ] {
            let outcome = try await documentPageOutcome(text: text, storedWords: nil, scores: ["receipt": 0.80])
            #expect(outcome == (waits ? .deferred(reason: .dependencyNotSettled, retryAfter: nil) : .completedEmpty))
        }
        let recognized = MLDerivedPipelineOutput(
            payload: Data(), normalizedSearchTokens: (0..<8).map { "word\($0)" })
        let outcome = try await documentPageOutcome(
            text: .completed(recognized), storedWords: nil, scores: ["receipt": 0.80])
        guard case .completed = outcome else {
            Issue.record("Expected a recognized document, got \(outcome)")
            return
        }
    }

    /// Runs the document page stage alone, or after `text` in the same pass.
    private func documentPageOutcome(
        text: AppleVisionPipelineExecutor.ArtifactAnalysisResult? = nil, storedWords: Int?, scores: [String: Float]
    ) async throws -> MLPipelineStageOutcome {
        let labels = scores.map { MLClassificationObservation(identifier: $0.key, confidence: $0.value) }
        let executor = AppleVisionPipelineExecutor(
            imageSource: CountingVisionImageSource(outcome: .image(try sourceImage())),
            resultAnalyzer: { _, contexts in
                guard let context = contexts[.imageClassification] else {
                    return text.map { [.documentRecognition: $0] } ?? [:]
                }
                guard let artifact = try? MLNativeClassificationArtifact(context: context, classifications: labels),
                    let payload = try? JSONEncoder().encode(artifact)
                else {
                    Issue.record("Could not encode classification fixture")
                    return [:]
                }
                return [.imageClassification: .completed(.init(payload: payload, normalizedSearchTokens: []))]
            },
            storedWords: { _ in storedWords })
        let kinds: [MLNativeAnalysisKind] = (text == nil ? [] : [.documentRecognition]) + [.imageClassification]
        return try #require(await executor.execute(try makePlan(kinds: kinds, documentPage: true)).last).outcome
    }

    @Test(arguments: [false, true])
    func releasingMLImagesRejectsLateDecodeAndAllowsFreshRequests(cancel: Bool) async throws {
        let image = try sourceImage()
        let gate = ImageSourceDecodeGate()
        let source = CachedThumbnailMLImageSource(resolve: { _ in
            await gate.decode()
            return .image(image)
        })
        let plan = try makePlan(kinds: [.textRecognition, .barcodeDetection])
        let executor = AppleVisionPipelineExecutor(imageSource: source) { _, _ in
            Issue.record("A decode from before memory release must be discarded")
            return [:]
        }
        let first = Task { await executor.execute(plan) }
        await gate.waitForStart()
        if cancel { first.cancel() } else { await source.releaseMemory() }
        await gate.release()
        let expected: MLPipelineStageOutcome = cancel ? .cancelled : .suspended(.memoryPressure)
        #expect(await first.value.map(\.outcome) == [expected, expected])
        #expect(await gate.calls == 1)
        guard case .image = await source.image(for: plan.asset.uid) else {
            Issue.record("The next decode in the new epoch must work")
            return
        }
        #expect(await gate.calls == 2)
    }

    @Test func unavailableCachedImageDefersAllStagesWithoutConsumingFailureBudget() async throws {
        let executor = AppleVisionPipelineExecutor(
            imageSource: CountingVisionImageSource(outcome: .transientFailure),
            analyze: { _, _ in
                Issue.record("Vision must not run without an image")
                return [:]
            }
        )
        let results = await executor.execute(try makePlan(kinds: [.textRecognition, .barcodeDetection]))
        #expect(
            results.allSatisfy {
                $0.outcome == .deferred(reason: .sourceNotResident, retryAfter: nil)
            })
    }

    @Test func cachedThumbnailFailureContractPreservesUnavailableAndCorruptCategories() async throws {
        let unavailableExecutor = AppleVisionPipelineExecutor(
            imageSource: CountingVisionImageSource(
                outcome: .permanentFailure(
                    reason: CachedThumbnailMLImageSourceFailureReason.unavailable.rawValue)),
            analyze: { _, _ in
                Issue.record("Vision must not run without an available source")
                return [:]
            }
        )
        let unavailable = await unavailableExecutor.execute(
            try makePlan(kinds: [.textRecognition, .barcodeDetection]))
        #expect(unavailable.allSatisfy { $0.outcome == .skipped(.sourceUnavailable) })

        let corruptExecutor = AppleVisionPipelineExecutor(
            imageSource: CountingVisionImageSource(outcome: .permanentFailure(reason: "other source error")),
            analyze: { _, _ in
                Issue.record("Vision must not run for a corrupt source")
                return [:]
            }
        )
        let corrupt = await corruptExecutor.execute(
            try makePlan(kinds: [.textRecognition, .barcodeDetection]))
        #expect(corrupt.allSatisfy { $0.outcome == .permanentInputFailure(reason: .sourceCorrupt) })
    }

    @Test func structuredDocumentProducesIndependentSearchArtifactsWithoutFlatteningLayout() throws {
        let bounds = try MLNormalizedRect(x: 0.1, y: 0.2, width: 0.6, height: 0.3)
        let snapshot = AppleVisionPipelineExecutor.StructuredDocumentSnapshot(
            languages: ["de", "en"],
            text: [.init(text: "Rechnung Nummer 42", languages: ["de"], confidence: 0.98, bounds: bounds)],
            barcodes: [.init(payload: "INV-42", symbology: "qr", confidence: 1, bounds: bounds)],
            regions: [
                .init(
                    kind: .tableCell,
                    text: "Rechnung Nummer 42",
                    groupIndex: 0,
                    row: 1,
                    rowSpan: 2,
                    column: 3,
                    columnSpan: 1,
                    confidence: 0.98,
                    bounds: bounds
                )
            ]
        )
        let outputs = try AppleVisionPipelineExecutor.encodedDocumentOutputs(
            snapshot,
            contexts: try nativeContexts(kinds: [
                .textRecognition,
                .documentRecognition,
                .barcodeDetection,
            ])
        )

        #expect(
            Set(outputs.keys)
                == Set<MLNativeAnalysisKind>([
                    .textRecognition,
                    .documentRecognition,
                    .barcodeDetection,
                ]))
        #expect(outputs[.textRecognition]?.normalizedSearchTokens.contains("rechnung") == true)
        #expect(outputs[.documentRecognition]?.normalizedSearchTokens.contains("nummer") == true)
        #expect(Set(outputs[.barcodeDetection]?.normalizedSearchTokens ?? []) == ["inv", "42"])
        let payload = try #require(outputs[.documentRecognition]?.payload)
        let document = try JSONDecoder().decode(MLStructuredDocumentArtifact.self, from: payload)
        let cell = try #require(document.regions.first)
        #expect(cell.groupIndex == 0)
        #expect(cell.row == 1)
        #expect(cell.rowSpan == 2)
        #expect(cell.column == 3)
        #expect(cell.columnSpan == 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ENCRYPTED_MEMORIES_RUN_VISION_QUALIFICATION"] == "1"))
    func structuredDocumentQualificationFixture() async throws {
        let imageSource = CountingVisionImageSource(
            outcome: .image(CoreMLSourceImage(cgImage: try qualificationDocumentImage()))
        )
        let executor = AppleVisionPipelineExecutor(imageSource: imageSource)
        let capabilitySnapshot = await AppleVisionCapabilityProvider().capabilitySnapshot()
        let revisions = Dictionary(
            uniqueKeysWithValues: capabilitySnapshot.capabilities.compactMap {
                capability -> (MLNativeAnalysisKind, String)? in
                capability.selectedRevision.map { (capability.kind, $0) }
            })
        let startedAt = ContinuousClock.now
        let results = await executor.execute(
            try makePlan(
                kinds: [
                    .textRecognition,
                    .documentRecognition,
                    .barcodeDetection,
                    .imageFeaturePrint,
                    .rectangles,
                    .imageClassification,
                    .imageAesthetics,
                ], revisions: revisions))
        let duration = ContinuousClock.now - startedAt
        let completedKinds = Set(
            results.compactMap { result -> MLNativeAnalysisKind? in
                guard case .completed = result.outcome,
                    case .native(_, let kind, _) = result.workItem.artifact.producer
                else { return nil }
                return kind
            })
        let payloadBytes = Dictionary(
            uniqueKeysWithValues: results.compactMap {
                result -> (String, Int)? in
                guard case .completed(let output) = result.outcome,
                    case .native(_, let kind, _) = result.workItem.artifact.producer
                else { return nil }
                return (kind.rawValue, output.payload.count)
            })

        #expect(await imageSource.calls == 1)
        #expect(completedKinds.contains(.documentRecognition))
        #expect(completedKinds.contains(.textRecognition))
        #expect(completedKinds.contains(.barcodeDetection))
        #expect(completedKinds.contains(.imageFeaturePrint))
        #expect(completedKinds.contains(.rectangles))
        print(
            "Vision document qualification: \(duration), decodes=1, "
                + "outputs=\(completedKinds.map(\.rawValue).sorted()), payloadBytes=\(payloadBytes)"
        )
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ENCRYPTED_MEMORIES_RUN_VISION_QUALIFICATION"] == "1"))
    func boundedVisionBatchQualificationFixture() async throws {
        let imageSource = CountingVisionImageSource(
            outcome: .image(CoreMLSourceImage(cgImage: try qualificationDocumentImage()))
        )
        let executor = AppleVisionPipelineExecutor(imageSource: imageSource)
        let capabilitySnapshot = await AppleVisionCapabilityProvider().capabilitySnapshot()
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "qualification",
            capabilitySnapshot: capabilitySnapshot
        )
        let expectedKinds: Set<MLNativeAnalysisKind> = Set(
            configuration.executionKey.artifacts.compactMap {
                guard case .native(_, let kind, _) = $0.producer else { return nil }
                return kind
            })
        let assetCount = 5
        let startedAt = Date()
        var payloadBytes = 0
        for index in 0..<assetCount {
            let results = await executor.execute(
                try makePlan(
                    configuration: configuration,
                    nodeID: "photo-\(index)"
                ))
            #expect(results.count == expectedKinds.count)
            let actualKinds: Set<MLNativeAnalysisKind> = Set(
                results.compactMap {
                    guard case .native(_, let kind, _) = $0.workItem.artifact.producer else { return nil }
                    return kind
                })
            #expect(actualKinds == expectedKinds)
            let unexpected = results.compactMap { result -> String? in
                switch result.outcome {
                case .completed, .completedEmpty:
                    return nil
                default:
                    guard case .native(_, let kind, _) = result.workItem.artifact.producer else {
                        return "unknown=\(String(describing: result.outcome))"
                    }
                    return "\(kind.rawValue)=\(String(describing: result.outcome))"
                }
            }
            if !unexpected.isEmpty {
                print("Vision qualification unexpected outcomes: \(unexpected.sorted())")
            }
            #expect(
                results.allSatisfy { result in
                    switch result.outcome {
                    case .completed(let output):
                        payloadBytes += output.payload.count
                        return true
                    case .completedEmpty:
                        return true
                    default:
                        return false
                    }
                })
        }
        let elapsed = Date().timeIntervalSince(startedAt)
        let assetsPerSecond = Double(assetCount) / elapsed

        #expect(await imageSource.calls == assetCount)
        print(
            "Vision batch qualification: assets=\(assetCount), stages=\(expectedKinds.count), seconds=\(elapsed), "
                + "assetsPerSecond=\(assetsPerSecond), decodes=\(await imageSource.calls), "
                + "payloadBytes=\(payloadBytes)"
        )
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ENCRYPTED_MEMORIES_RUN_VISION_QUALIFICATION"] == "1"))
    func boundedConcurrentVisionQualificationFixture() async throws {
        let imageSource = CountingVisionImageSource(
            outcome: .image(CoreMLSourceImage(cgImage: try qualificationDocumentImage()))
        )
        let executor = AppleVisionPipelineExecutor(imageSource: imageSource)
        let capabilitySnapshot = await AppleVisionCapabilityProvider().capabilitySnapshot()
        let configuration = try MLNativeSearchConfiguration(
            accountIdentifier: "qualification",
            capabilitySnapshot: capabilitySnapshot
        )
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = MLSearchKeyDerivation.localDerivedDataKeys(accountUID: "qualification", keyPassword: "fixture")
        let store = try #require(
            SQLiteMLDerivedPipelineStore(
                url: root.appendingPathComponent("derived.sqlite"), cipher: CryptoKitMLDerivedDataCipher(keys: keys)))
        let assets = try (0..<6).map {
            try MLPipelineAssetRevision(
                uid: PhotoUID(volumeID: "volume", nodeID: "concurrent-\($0)"),
                sourceRevision: "photo"
            )
        }
        #expect(store.enqueue(assets, for: configuration.executionKey))

        let startedAt = Date()
        let outcome = await MLIndexRunner.runDerivedPass(
            key: configuration.executionKey,
            store: store,
            executor: executor,
            configuration: .init(
                chunkSize: assets.count,
                maximumConcurrentDerivedAssets: 3
            )
        )
        let elapsed = Date().timeIntervalSince(startedAt)

        #expect(outcome.reason == .drained)
        #expect(outcome.progress.isComplete)
        #expect(await imageSource.calls == assets.count)
        print(
            "Vision concurrent qualification: assets=\(assets.count), "
                + "stages=\(configuration.executionKey.artifacts.count), seconds=\(elapsed), "
                + "assetsPerSecond=\(Double(assets.count) / elapsed), concurrency=3"
        )
    }

    private func makePlan(
        configuration: MLNativeSearchConfiguration,
        nodeID: String
    ) throws -> MLAssetAnalysisPlan {
        let asset = try MLPipelineAssetRevision(
            uid: PhotoUID(volumeID: "volume", nodeID: nodeID),
            sourceRevision: "photo"
        )
        let work = configuration.executionKey.artifacts
            .sorted { $0.stableNamespace < $1.stableNamespace }
            .map { MLDerivedPipelineWorkItem(asset: asset, artifact: $0) }
        return try MLAssetAnalysisPlan(asset: asset, workItems: work)
    }

    private func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds)
            + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }

    private func makePlan(
        kinds: [MLNativeAnalysisKind],
        revisions: [MLNativeAnalysisKind: String] = [:],
        nodeID: String = "photo",
        documentPage: Bool = false
    ) throws -> MLAssetAnalysisPlan {
        let asset = try MLPipelineAssetRevision(
            uid: PhotoUID(volumeID: "volume", nodeID: nodeID),
            sourceRevision: "photo"
        )
        let work = try kinds.map { kind in
            let output: MLAnalysisOutputDescriptor =
                switch kind {
                case .textRecognition: .recognizedText
                case .documentRecognition: .structuredDocument
                case .barcodeDetection: .barcodePayload
                case .imageFeaturePrint: .featurePrint
                case .rectangles: .geometry
                case .imageClassification: .classifications
                case .imageAesthetics: .qualityMetrics
                default: .recognizedText
                }
            let artifact = try MLDerivedArtifactIdentity(
                pipelineID: .nativeSearch,
                stageID: documentPage && kind == .imageClassification
                    ? SmartCollectionID.documents.stageID : MLStageID(rawValue: kind.rawValue),
                producer: .native(
                    providerIdentifier: "apple.vision",
                    kind: kind,
                    requestRevision: revisions[kind] ?? "revision1"
                ),
                preprocessingRevision: MLNativeSearchConfiguration.preprocessingRevision,
                output: output,
                schemaEpoch: 1
            )
            return MLDerivedPipelineWorkItem(
                asset: asset,
                artifact: artifact
            )
        }
        return try MLAssetAnalysisPlan(asset: asset, workItems: work)
    }

    private func nativeContexts(
        kinds: [MLNativeAnalysisKind]
    ) throws -> [MLNativeAnalysisKind: MLNativeResultContext] {
        try Dictionary(
            uniqueKeysWithValues: kinds.map { kind in
                (
                    kind,
                    try MLNativeResultContext(
                        providerIdentifier: "apple.vision",
                        analysisKind: kind,
                        requestRevision: "revision1",
                        preprocessingRevision: MLNativeSearchConfiguration.preprocessingRevision,
                        schemaEpoch: 1
                    )
                )
            })
    }

    private func sourceImage() throws -> CoreMLSourceImage {
        let context = try #require(
            CGContext(
                data: nil,
                width: 2,
                height: 2,
                bitsPerComponent: 8,
                bytesPerRow: 8,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        return CoreMLSourceImage(cgImage: try #require(context.makeImage()))
    }

    private func qualificationDocumentImage() throws -> CGImage {
        let width = 1_200
        let height = 1_600
        let context = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        let page = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(page)
        context.setStrokeColor(CGColor(gray: 0.1, alpha: 1))
        context.setLineWidth(4)
        context.stroke(page.insetBy(dx: 50, dy: 50))
        for x in [100, 600, 1_100] {
            context.move(to: CGPoint(x: x, y: 600))
            context.addLine(to: CGPoint(x: x, y: 1_050))
        }
        for y in [600, 750, 900, 1_050] {
            context.move(to: CGPoint(x: 100, y: y))
            context.addLine(to: CGPoint(x: 1_100, y: y))
        }
        context.strokePath()

        let text = """
            RECHNUNG 42

            Kunde: Encrypted Memories
            Datum: 15. Juli 2026

            Artikel                         Betrag
            Lokale OCR                      12,00 EUR
            Strukturierte Dokumente         30,00 EUR

            Gesamt                          42,00 EUR
            """
        let attributed = NSAttributedString(
            string: text,
            attributes: [
                kCTFontAttributeName as NSAttributedString.Key: CTFontCreateWithName("Helvetica" as CFString, 42, nil),
                kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 0, alpha: 1),
            ]
        )
        let frameSetter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(rect: CGRect(x: 120, y: 430, width: 960, height: 1_000), transform: nil)
        CTFrameDraw(CTFramesetterCreateFrame(frameSetter, CFRange(), path, nil), context)

        let qrData = Data("ENCRYPTED-MEMORIES-TASK-04".utf8)
        if let filter = CIFilter(name: "CIQRCodeGenerator") {
            filter.setValue(qrData, forKey: "inputMessage")
            filter.setValue("H", forKey: "inputCorrectionLevel")
            if let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
                let qr = CIContext(options: [.useSoftwareRenderer: false]).createCGImage(output, from: output.extent)
            {
                context.interpolationQuality = .none
                context.draw(qr, in: CGRect(x: 820, y: 100, width: 260, height: 260))
            }
        }
        return try #require(context.makeImage())
    }

    @Test func onlyAConfidentCatOrDogIsStored() throws {
        let bounds = try MLNormalizedRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)
        func region(_ label: String, _ labelConfidence: Float, _ objectConfidence: Float) -> MLDetectedRegion? {
            AppleVisionPetRule.region(
                label: label, labelConfidence: labelConfidence, objectConfidence: objectConfidence, bounds: bounds)
        }
        #expect(region("Dog", 0.9, 0.9)?.species == .dog)
        #expect(region("catHead", 0.9, 0.9)?.species == .cat)
        #expect(region("Cat", 0.9, 0.5) == nil, "a sure label on an unsure object is a weak detection")
        #expect(region("Bird", 1, 1) == nil)
    }
}

private actor CountingVisionImageSource: CoreMLImageSource {
    private let outcome: CoreMLImageSourceOutcome
    private(set) var calls = 0

    init(outcome: CoreMLImageSourceOutcome) { self.outcome = outcome }

    func image(for uid: PhotoUID) async -> CoreMLImageSourceOutcome {
        calls += 1
        return outcome
    }
}

private actor ImageSourceDecodeGate {
    private(set) var calls = 0
    private var started: CheckedContinuation<Void, Never>?
    private var blocked: CheckedContinuation<Void, Never>?
    private var released = false

    func decode() async {
        calls += 1
        started?.resume()
        started = nil
        guard !released else { return }
        await withCheckedContinuation { blocked = $0 }
    }

    func waitForStart() async {
        guard calls == 0 else { return }
        await withCheckedContinuation { started = $0 }
    }

    func release() {
        released = true
        blocked?.resume()
        blocked = nil
    }
}
