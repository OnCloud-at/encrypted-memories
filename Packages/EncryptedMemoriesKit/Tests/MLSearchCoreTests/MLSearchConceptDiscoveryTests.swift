import Foundation
import PhotosCore
import Testing

@testable import MLSearchCore

@Suite struct MLSearchConceptDiscoveryTests {
    private let nature = MLSearchConcept(id: "nature", prompt: "a photo of a nature landscape", systemImage: "leaf")
    private let dog = MLSearchConcept(id: "dog", prompt: "a photo of a dog", systemImage: "dog")
    private let beach = MLSearchConcept(
        id: "beach", prompt: "a photo of a beach by the sea", systemImage: "beach.umbrella")

    @Test func conceptsNeedEnoughHitsAndSensitiveMatchesNeverCount() async throws {
        let beachHits = uids("b", 0..<8)
        let sensitive = Set(beachHits.prefix(4))
        let responses: [String: [PhotoUID]] = [
            nature.prompt: uids("n", 0..<10),
            dog.prompt: uids("d", 0..<3),
            beach.prompt: beachHits,
            MLSearchConceptCatalog.sensitivePrompts[0]: Array(sensitive),
        ]
        let search: MLSearchConceptDiscovery.Search = { prompt, _ in responses[prompt] ?? [] }

        let gate = try await MLSearchConceptDiscovery.sensitiveUIDs(search: search)
        let evidence = await MLSearchConceptDiscovery.evaluate(
            concepts: [nature, dog, beach],
            coveredAssetCount: 100,
            sensitiveUIDs: gate,
            search: search
        )

        #expect(gate == sensitive)
        #expect(evidence.map(\.concept.id) == ["nature"])
    }

    @Test func theSensitiveGateFailsClosedWhenAnyQueryFails() async {
        struct QueryFailure: Error {}
        await #expect(throws: QueryFailure.self) {
            _ = try await MLSearchConceptDiscovery.sensitiveUIDs { prompt, _ in
                if prompt == MLSearchConceptCatalog.sensitivePrompts[1] { throw QueryFailure() }
                return []
            }
        }
    }

    private func uids(_ prefix: String, _ range: Range<Int>) -> [PhotoUID] {
        range.map { PhotoUID(volumeID: "v", nodeID: "\(prefix)\($0)") }
    }
}

extension MLSearchConceptDiscovery {
    /// Evaluates the curated concepts. `sensitiveUIDs` must come from a successful `sensitiveUIDs(search:)`;
    /// those items never count towards a concept. A failed concept query skips only that concept.
    fileprivate static func evaluate(
        concepts: [MLSearchConcept] = MLSearchConceptCatalog.curated,
        coveredAssetCount: Int,
        sensitiveUIDs: Set<PhotoUID>,
        limit: Int = 400,
        maximumOverlap: Double = 0.8,
        search: MLSearchConceptDiscovery.Search
    ) async -> [MLSearchConceptEvidence] {
        await evaluateWithCompletion(
            concepts: concepts, coveredAssetCount: coveredAssetCount, sensitiveUIDs: sensitiveUIDs,
            limit: limit, maximumOverlap: maximumOverlap, search: search
        ).evidence
    }
}
