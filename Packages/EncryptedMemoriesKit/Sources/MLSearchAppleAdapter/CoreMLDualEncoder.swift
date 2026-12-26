import CoreGraphics
@preconcurrency import CoreML
import Foundation
import ImageIO
import MLSearchCore
import PhotosCore
import Vision

public struct CoreMLSourceImage: @unchecked Sendable {
    public let cgImage: CGImage
    public let orientation: CGImagePropertyOrientation

    public init(cgImage: CGImage, orientation: CGImagePropertyOrientation = .up) {
        self.cgImage = cgImage
        self.orientation = orientation
    }
}

public enum CoreMLImageSourceOutcome: @unchecked Sendable {
    case image(CoreMLSourceImage)
    case permanentFailure(reason: String)
    case transientFailure
}

public protocol CoreMLImageSource: Sendable {
    func image(for uid: PhotoUID) async -> CoreMLImageSourceOutcome
    /// The stored thumbnail at up to `pixels`. It reads this device only and keeps nothing in memory.
    func storedImage(for uid: PhotoUID, pixels: CGFloat) async -> CoreMLImageSourceOutcome
}

extension CoreMLImageSource {
    public func storedImage(for uid: PhotoUID, pixels: CGFloat) async -> CoreMLImageSourceOutcome {
        await image(for: uid)
    }
}

/// How source pixels reach the model's square input. Identified by the catalog entry's
/// `preprocessingID`; CLIP-family recipes center-crop, SigLIP-family recipes squash-resize.
public enum CoreMLImageCropMode: Sendable, Equatable {
    case centerCrop
    case scaleFill

    var visionOption: VNImageCropAndScaleOption {
        switch self {
        case .centerCrop: .centerCrop
        case .scaleFill: .scaleFill
        }
    }
}

public struct CoreMLDualEncoderSchema: Sendable, Equatable {
    public var imageFunction = "image"
    public var textFunction = "text"
    public var imageInput = "image"
    public var tokenInput = "input_ids"
    /// `nil` for families whose text tower pools internally (SigLIP): ids are the only input.
    public var endTokenMaskInput: String? = "eot_mask"
    public var embeddingOutput = "embedding"
    public var contextLength = CLIPBPETokenizer.contextLength
    /// Expected square input side of the image encoder; `nil` skips the size check (tests
    /// with synthetic models). Catalog-driven sessions always set it.
    public var imagePixelSide: Int?
    /// Pixel path into the square input (from the entry's `preprocessingID`).
    public var imageCropMode: CoreMLImageCropMode = .centerCrop

    public init() {}

    /// The schema is DATA bound to the catalog entry; one generic dual-encoder runtime,
    /// no per-model code paths.
    public init(contract: MLModelRuntimeContract) {
        self.imageFunction = contract.imageFunctionName
        self.textFunction = contract.textFunctionName
        self.imageInput = contract.imageInputName
        self.tokenInput = contract.tokenInputName
        self.endTokenMaskInput = contract.endTokenMaskInputName
        self.embeddingOutput = contract.embeddingOutputName
        self.contextLength = contract.textContextLength
        self.imagePixelSide = contract.imagePixelSide
    }
}

public enum CoreMLDualEncoderError: Error, Equatable {
    case descriptorMismatch
    case invalidStaticInputContract(String)
    case invalidOutputSchema(String)
    case invalidEmbedding
}

public actor CoreMLDualEncoder: MLAssetEmbedder, MLTextQueryEncoder {
    private let descriptor: MLModelDescriptor
    private let imageSource: any CoreMLImageSource
    private let tokenizer: any MLTextTokenizer
    private let schema: CoreMLDualEncoderSchema
    private let model: CoreMLResidentModel
    private let imageConstraint: MLImageConstraint

    public init(
        modelURL: URL,
        descriptor: MLModelDescriptor,
        imageSource: any CoreMLImageSource,
        tokenizer: any MLTextTokenizer,
        schema: CoreMLDualEncoderSchema = CoreMLDualEncoderSchema(),
        computePolicy: CoreMLComputePolicy = .default
    ) async throws {
        let modelAsset = try MLModelAsset(url: modelURL)
        async let imageDescription = modelAsset.modelDescription(of: schema.imageFunction)
        async let textDescription = modelAsset.modelDescription(of: schema.textFunction)
        let imageConstraint = try Self.validate(
            imageDescription: await imageDescription,
            textDescription: await textDescription,
            descriptor: descriptor,
            schema: schema
        )

        self.descriptor = descriptor
        self.imageSource = imageSource
        self.tokenizer = tokenizer
        self.schema = schema
        self.model = CoreMLResidentModel(asset: modelAsset, computePolicy: computePolicy)
        self.imageConstraint = imageConstraint
    }

    public func embed(uid: PhotoUID, descriptor: MLModelDescriptor) async -> MLEmbeddingOutcome {
        guard descriptor == self.descriptor else {
            return .permanentFailure(reason: "model descriptor mismatch")
        }

        switch await imageSource.image(for: uid) {
        case .image(let source):
            do {
                try Task.checkCancellation()
                let feature = try MLFeatureValue(
                    cgImage: source.cgImage,
                    orientation: source.orientation,
                    constraint: imageConstraint,
                    options: [.cropAndScale: schema.imageCropMode.visionOption.rawValue]
                )
                return .embedded(
                    try await model.embedding(
                        function: schema.imageFunction, inputs: [schema.imageInput: feature],
                        output: schema.embeddingOutput, dimension: descriptor.embeddingDimension))
            } catch let error as CoreMLDualEncoderError {
                let failure = AppleSmartSearchRuntimeFailureTranslator.translate(error)
                if failure.isPermanent {
                    return .permanentFailure(reason: failure.debugDescription)
                }
                return .transientFailure
            } catch {
                return .transientFailure
            }
        case .permanentFailure(let reason):
            return .permanentFailure(reason: reason)
        case .transientFailure:
            return .transientFailure
        }
    }

    public func encode(text: String, descriptor: MLModelDescriptor) async throws -> ContiguousArray<Float32> {
        try Task.checkCancellation()
        guard descriptor == self.descriptor else { throw CoreMLDualEncoderError.descriptorMismatch }
        let tokenized = try tokenizer.tokenize(text)
        guard tokenized.inputIDs.count == schema.contextLength,
            tokenized.endTokenIndex >= 0,
            tokenized.endTokenIndex < schema.contextLength
        else {
            throw CoreMLDualEncoderError.invalidStaticInputContract("tokenizer output")
        }

        let inputs = try CoreMLArrayCodec.textInputs(tokenized)
        var features: [String: MLFeatureValue] = [schema.tokenInput: MLFeatureValue(multiArray: inputs.ids)]
        if let maskInput = schema.endTokenMaskInput {
            features[maskInput] = MLFeatureValue(multiArray: inputs.endMask)
        }
        return try await model.embedding(
            function: schema.textFunction, inputs: features,
            output: schema.embeddingOutput, dimension: descriptor.embeddingDimension)
    }

    public func releaseModel() { model.release() }

    private static func validate(
        imageDescription: MLModelDescription,
        textDescription: MLModelDescription,
        descriptor: MLModelDescriptor,
        schema: CoreMLDualEncoderSchema
    ) throws -> MLImageConstraint {
        let imageConstraint = try validateImage(imageDescription, descriptor: descriptor, schema: schema)
        guard let tokenDescription = textDescription.inputDescriptionsByName[schema.tokenInput],
            tokenDescription.type == .multiArray,
            let tokenConstraint = tokenDescription.multiArrayConstraint,
            tokenConstraint.dataType == .int32,
            tokenConstraint.shape.map(\.intValue).reduce(1, *) == schema.contextLength
        else {
            throw CoreMLDualEncoderError.invalidStaticInputContract(schema.tokenInput)
        }

        if let maskInputName = schema.endTokenMaskInput {
            guard let maskDescription = textDescription.inputDescriptionsByName[maskInputName],
                maskDescription.type == .multiArray,
                let maskConstraint = maskDescription.multiArrayConstraint,
                maskConstraint.dataType == .float32,
                maskConstraint.shape.map(\.intValue).reduce(1, *) == schema.contextLength
            else {
                throw CoreMLDualEncoderError.invalidStaticInputContract(maskInputName)
            }
        } else {
            // Contract says ids-only (SigLIP-style): an artifact that demands more text inputs
            // cannot be satisfied; refuse before activation instead of failing at inference.
            guard textDescription.inputDescriptionsByName.count == 1 else {
                throw CoreMLDualEncoderError.invalidStaticInputContract("unexpected extra text inputs")
            }
        }

        try validateOutput(textDescription, descriptor: descriptor, schema: schema)
        return imageConstraint
    }

    static func validateImage(
        _ imageDescription: MLModelDescription,
        descriptor: MLModelDescriptor,
        schema: CoreMLDualEncoderSchema
    ) throws -> MLImageConstraint {
        guard let imageInput = imageDescription.inputDescriptionsByName[schema.imageInput],
            imageInput.type == .image,
            let imageConstraint = imageInput.imageConstraint
        else {
            throw CoreMLDualEncoderError.invalidStaticInputContract(schema.imageInput)
        }
        if let side = schema.imagePixelSide {
            guard imageConstraint.pixelsWide == side, imageConstraint.pixelsHigh == side else {
                throw CoreMLDualEncoderError.invalidStaticInputContract(
                    "\(schema.imageInput) expects \(side)x\(side), artifact is "
                        + "\(imageConstraint.pixelsWide)x\(imageConstraint.pixelsHigh)"
                )
            }
        }

        try validateOutput(imageDescription, descriptor: descriptor, schema: schema)
        return imageConstraint
    }

    private static func validateOutput(
        _ description: MLModelDescription,
        descriptor: MLModelDescriptor,
        schema: CoreMLDualEncoderSchema
    ) throws {
        guard let output = description.outputDescriptionsByName[schema.embeddingOutput],
            output.type == .multiArray,
            let constraint = output.multiArrayConstraint,
            constraint.shape.map(\.intValue).reduce(1, *) == descriptor.embeddingDimension,
            constraint.dataType == .float16 || constraint.dataType == .float32 || constraint.dataType == .double
        else {
            throw CoreMLDualEncoderError.invalidOutputSchema(schema.embeddingOutput)
        }
    }
}

enum CoreMLArrayCodec {
    static func textInputs(_ text: MLTokenizedText) throws -> (ids: MLMultiArray, endMask: MLMultiArray) {
        let count = text.inputIDs.count
        let ids = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        let endMask = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .float32)
        let idPointer = ids.dataPointer.assumingMemoryBound(to: Int32.self)
        let maskPointer = endMask.dataPointer.assumingMemoryBound(to: Float32.self)
        for index in 0..<count {
            idPointer[index] = text.inputIDs[index]
            maskPointer[index] = index == text.endTokenIndex ? 1 : 0
        }
        return (ids, endMask)
    }

    static func float32Values(from array: MLMultiArray) throws -> ContiguousArray<Float32> {
        guard isContiguous(array) else {
            return ContiguousArray((0..<array.count).map { array[$0].floatValue })
        }

        switch array.dataType {
        case .float32:
            let pointer = array.dataPointer.assumingMemoryBound(to: Float32.self)
            return ContiguousArray(UnsafeBufferPointer(start: pointer, count: array.count))
        case .float16:
            let pointer = array.dataPointer.assumingMemoryBound(to: UInt16.self)
            return ContiguousArray((0..<array.count).map { float32(fromIEEE754Half: pointer[$0]) })
        case .double:
            let pointer = array.dataPointer.assumingMemoryBound(to: Double.self)
            return ContiguousArray((0..<array.count).map { Float32(pointer[$0]) })
        default:
            throw CoreMLDualEncoderError.invalidEmbedding
        }
    }

    private static func isContiguous(_ array: MLMultiArray) -> Bool {
        var expected = 1
        for index in stride(from: array.shape.count - 1, through: 0, by: -1) {
            if array.strides[index].intValue != expected { return false }
            expected *= array.shape[index].intValue
        }
        return true
    }

    static func float32(fromIEEE754Half bits: UInt16) -> Float32 {
        // One shared binary16 implementation: the persistent index (Core) and the CoreML
        // output path must decode identically.
        MLFloat16Codec.float32(fromBits: bits)
    }
}
