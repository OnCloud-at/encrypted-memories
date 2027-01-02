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

    private func context(_ kind: MLNativeAnalysisKind) throws -> MLNativeResultContext {
        try MLNativeResultContext(
            providerIdentifier: "apple.vision",
            analysisKind: kind,
            requestRevision: "revision3",
            preprocessingRevision: "bounded-image-v1",
            schemaEpoch: 1
        )
    }
}
