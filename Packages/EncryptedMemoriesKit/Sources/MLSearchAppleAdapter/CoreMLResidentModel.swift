@preconcurrency import CoreML
import MLSearchCore

/// One model asset with at most one function in memory. An encoder actor owns it.
final class CoreMLResidentModel {
    private let asset: MLModelAsset
    private let computePolicy: CoreMLComputePolicy
    private var active: (model: MLModel, function: String, policy: CoreMLComputePolicy)?
    private var generation: UInt64 = 0

    init(asset: MLModelAsset, computePolicy: CoreMLComputePolicy) {
        self.asset = asset
        self.computePolicy = computePolicy
    }

    func release() {
        generation &+= 1
        active = nil
    }

    func embedding(
        function: String, inputs: [String: MLFeatureValue], output: String, dimension: Int,
        check: @Sendable () async throws -> Void = {},
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> ContiguousArray<Float32> {
        let provider = try MLDictionaryFeatureProvider(dictionary: inputs)
        let model = try await model(for: function)
        try Task.checkCancellation()
        try await check()
        let result = try await model.prediction(from: provider)
        try Task.checkCancellation()
        guard let array = result.featureValue(for: output)?.multiArrayValue, array.count == dimension else {
            throw CoreMLDualEncoderError.invalidEmbedding
        }
        return try CoreMLArrayCodec.float32Values(from: array)
    }

    private func model(
        for function: String, isolation: isolated (any Actor)? = #isolation
    ) async throws -> MLModel {
        try Task.checkCancellation()
        let policy = computePolicy.resolved(requiresCPUOnly: CoreMLComputePolicy.requiresCPUOnly)
        if let active, active.function == function, active.policy == policy { return active.model }

        // A multi-function CLIP asset can otherwise retain both large function models. Release
        // the inactive one before loading its replacement to keep device memory bounded.
        release()
        let loadGeneration = generation
        let configuration = policy.modelConfiguration
        configuration.functionName = function
        let loaded = try await MLModel.load(asset: asset, configuration: configuration)
        try Task.checkCancellation()
        guard loadGeneration == generation,
            policy == computePolicy.resolved(requiresCPUOnly: CoreMLComputePolicy.requiresCPUOnly)
        else { throw CancellationError() }
        active = (loaded, function, policy)
        return loaded
    }
}
