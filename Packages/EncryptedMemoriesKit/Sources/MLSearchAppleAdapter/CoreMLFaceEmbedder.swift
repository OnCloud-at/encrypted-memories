@preconcurrency import CoreML
import CoreVideo
import Foundation
import MLSearchCore

/// Turns one aligned face into the vector of the installed face model.
public actor CoreMLFaceEmbedder {
    public nonisolated let descriptor: MLModelDescriptor
    private let schema: CoreMLDualEncoderSchema
    private let model: CoreMLResidentModel

    /// Refuses a model file that does not match its catalog entry.
    public init(modelURL: URL, entry: MLModelCatalogEntry) async throws {
        let schema = CoreMLDualEncoderSchema(contract: entry.runtimeContract)
        let asset = try MLModelAsset(url: modelURL)
        let imageConstraint = try CoreMLDualEncoder.validateImage(
            await asset.modelDescription(of: schema.imageFunction), descriptor: entry.descriptor, schema: schema)
        guard imageConstraint.pixelFormatType == kCVPixelFormatType_32BGRA else {
            throw CoreMLDualEncoderError.invalidStaticInputContract(schema.imageInput)
        }
        descriptor = entry.descriptor
        self.schema = schema
        model = CoreMLResidentModel(asset: asset, computePolicy: .default)
    }

    public func embed(
        _ face: CVReadOnlyPixelBuffer, check: @Sendable () async throws -> Void
    ) async throws -> ContiguousArray<Float32> {
        try await check()
        return try await model.embedding(
            function: schema.imageFunction,
            inputs: [schema.imageInput: face.withUnsafeBuffer { MLFeatureValue(pixelBuffer: $0) }],
            output: schema.embeddingOutput, dimension: descriptor.embeddingDimension, check: check)
    }

    /// The next face loads the model again.
    public func releaseModel() { model.release() }
}
