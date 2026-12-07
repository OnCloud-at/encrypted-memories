import Foundation
import Testing

@testable import MLSearchCore

@Suite struct MLAnalysisArtifactContractsTests {
    @Test func featurePrintRejectsByteCountMismatchAndWrongNativeKind() throws {
        #expect(throws: MLAnalysisContractError.invalidFeaturePrint) {
            try MLFeaturePrintArtifact(
                context: context(.imageFeaturePrint),
                elementType: .float32,
                elementCount: 2,
                data: Data(repeating: 0, count: 4)
            )
        }
        #expect(throws: MLAnalysisContractError.nativeKindMismatch) {
            try MLRecognizedTextArtifact(context: context(.barcodeDetection), observations: [])
        }
    }

    @Test func decodingReappliesValidatedArtifactInvariants() throws {
        let invalidRect = Data(#"{"x":0.9,"y":0.2,"width":0.2,"height":0.4}"#.utf8)
        #expect(throws: MLAnalysisContractError.invalidNormalizedBounds) {
            try JSONDecoder().decode(MLNormalizedRect.self, from: invalidRect)
        }

        let valid = try MLFeaturePrintArtifact(
            context: context(.imageFeaturePrint),
            elementType: .float32,
            elementCount: 1,
            data: Data(repeating: 0, count: MemoryLayout<Float>.size)
        )
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any]
        )
        object["elementCount"] = 2
        let invalidFeature = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: MLAnalysisContractError.invalidFeaturePrint) {
            try JSONDecoder().decode(MLFeaturePrintArtifact.self, from: invalidFeature)
        }
    }

    @Test func modelRevisionChangeInvalidatesOnlyMatchingStageEpoch() throws {
        let output = MLAnalysisOutputDescriptor.recognizedText
        let oldOCR = try identity(stage: "ocr", revision: "revision2", output: output)
        let currentOCR = try identity(stage: "ocr", revision: "revision3", output: output)
        let unchangedBarcode = try identity(stage: "barcodes", revision: "revision1", output: .barcodePayload)
        let unrelatedPeople = try MLDerivedArtifactIdentity(
            pipelineID: .init(rawValue: "people"),
            stageID: .init(rawValue: "faces"),
            producer: .model(id: .init("sface"), revision: "r1", role: .regionEmbedder),
            preprocessingRevision: "face-crop-v1",
            output: .regionEmbedding(
                space: MLDescriptorSpace(identifier: "faces", revision: 1, dimension: 128),
                species: .human
            ),
            schemaEpoch: 1
        )

        let stale = MLDerivedArtifactInvalidationPolicy.staleArtifacts(
            existing: [oldOCR, unchangedBarcode, unrelatedPeople],
            current: [currentOCR, unchangedBarcode]
        )

        #expect(stale == [oldOCR])
        #expect(oldOCR.stableNamespace != currentOCR.stableNamespace)
        #expect(unchangedBarcode.stableNamespace == unchangedBarcode.stableNamespace)
    }

    private func context(_ kind: MLNativeAnalysisKind) throws -> MLNativeResultContext {
        try MLNativeResultContext(
            providerIdentifier: "apple.vision",
            analysisKind: kind,
            requestRevision: "revision3",
            preprocessingRevision: "bounded-image-v1",
            schemaEpoch: 1
        )
    }

    private func identity(
        stage: String,
        revision: String,
        output: MLAnalysisOutputDescriptor
    ) throws -> MLDerivedArtifactIdentity {
        try MLDerivedArtifactIdentity(
            pipelineID: .nativeSearch,
            stageID: .init(rawValue: stage),
            producer: .native(
                providerIdentifier: "apple.vision",
                kind: stage == "ocr" ? .textRecognition : .barcodeDetection,
                requestRevision: revision
            ),
            preprocessingRevision: "bounded-image-v1",
            output: output,
            schemaEpoch: 1
        )
    }
}
