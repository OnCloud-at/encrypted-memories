import Foundation
import Testing

@testable import MLSearchCore

@Suite struct MLRemoteModelCatalogV3Tests {
    private let baseURL = URL(string: "https://models.oncloud.at/models/")!
    private let tiny = MLModelCatalogEntry.tinyCLIPVit40M.id
    private let siglip = MLModelCatalogEntry.sigLIP2Base256.id

    private var resolver: MLRemoteModelCatalogResolver {
        MLRemoteModelCatalogResolver(trustedCatalog: .builtIn, allowedBaseURL: baseURL)
    }

    @Test func documentRoundTripsAndResolvesEveryPartWithItsOwnPlan() throws {
        let document = MLRemoteModelCatalogDocumentV3(
            catalogSequence: 7,
            models: [tinyModel(parts: [fullPart(), textPart(), imagePart()])]
        )

        let decoded = try JSONDecoder().decode(
            MLRemoteModelCatalogDocumentV3.self, from: JSONEncoder().encode(document))
        #expect(decoded == document)

        let catalog = try resolver.resolve(decoded)
        let entry = try #require(catalog.models.first)
        #expect(catalog.catalogSequence == 7)
        #expect(entry.id == tiny)
        #expect(entry.parts.map(\.role).sorted { $0.rawValue < $1.rawValue } == [.full, .image, .text])
        let text = try #require(entry.parts.first { $0.role == .text })
        #expect(text.plan.revision == "t1-aaaa")
        #expect(text.plan.items.map(\.artifact.relativePath) == ["TinyCLIPText.mlmodelc/weights.bin"])
        #expect(text.plan.items.first?.url.path == "/models/\(tiny.rawValue)/t1-aaaa/TinyCLIPText.mlmodelc/weights.bin")
    }

    @Test func aFullInstallServesBothRolesAndADedicatedPartServesOnlyItsOwn() throws {
        let entry = try #require(
            resolver.resolve(
                MLRemoteModelCatalogDocumentV3(
                    catalogSequence: 1, models: [tinyModel(parts: [fullPart(), textPart(), imagePart()])])
            ).models.first)
        let both: Set<MLModelCapability> = [.textEmbedding, .imageEmbedding]

        #expect(try entry.partsToInstall(providing: both, installed: ["r1-full"]).isEmpty)
        #expect(try entry.partsToInstall(providing: [.textEmbedding], installed: ["r1-full"]).isEmpty)
        #expect(try entry.partsToInstall(providing: [.textEmbedding], installed: []).map(\.role) == [.text])
        #expect(try entry.partsToInstall(providing: both, installed: ["t1-aaaa"]).map(\.role) == [.image])
        #expect(try entry.partsToInstall(providing: both, installed: []).map(\.role) == [.image, .text])
        #expect(try entry.partsToInstall(providing: both, installed: ["t1-aaaa", "i1-bbbb"]).isEmpty)
        // A part of another revision of the model is not installed.
        #expect(try entry.partsToInstall(providing: [.textEmbedding], installed: ["t1-old"]).map(\.role) == [.text])
    }

    @Test func aMissingDedicatedPartFallsBackToTheFullPartAndOtherwiseFails() throws {
        let withFull = try #require(
            resolver.resolve(
                MLRemoteModelCatalogDocumentV3(
                    catalogSequence: 1, models: [tinyModel(parts: [fullPart(), imagePart()])])
            ).models.first)
        #expect(try withFull.partsToInstall(providing: [.textEmbedding], installed: []).map(\.role) == [.full])
        #expect(
            try withFull.partsToInstall(providing: [.textEmbedding, .imageEmbedding], installed: []).map(\.role) == [
                .full
            ])

        let imageOnly = try #require(
            resolver.resolve(
                MLRemoteModelCatalogDocumentV3(catalogSequence: 1, models: [tinyModel(parts: [imagePart()])])
            ).models.first)
        #expect(throws: MLModularModelCatalogError.missingPart(model: tiny.rawValue, capability: "textEmbedding")) {
            _ = try imageOnly.partsToInstall(providing: [.textEmbedding], installed: [])
        }
    }

    @Test func anUnknownRoleIsIgnoredWhileTheKnownPartsStay() throws {
        let unknown = MLRemoteModelCatalogDocumentV3.Part(
            role: "futurePart", revision: "f1-cccc",
            artifacts: [artifact("Future.mlmodelc/weights.bin", revision: "f1-cccc")])
        let entry = try #require(
            resolver.resolve(
                MLRemoteModelCatalogDocumentV3(
                    catalogSequence: 1, models: [tinyModel(parts: [fullPart(), unknown])])
            ).models.first)

        #expect(entry.parts.map(\.role) == [.full])
    }

    @Test func rejectsABrokenPartInsteadOfServingIt() {
        let badHash = MLRemoteModelCatalogDocumentV3.Part(
            role: "text", revision: "t1-aaaa",
            artifacts: [
                artifact(
                    "TinyCLIPText.mlmodelc/weights.bin", revision: "t1-aaaa", sha256: String(repeating: "A", count: 64))
            ])
        #expect(throws: MLRemoteModelCatalogError.invalidHash("TinyCLIPText.mlmodelc/weights.bin")) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(catalogSequence: 1, models: [tinyModel(parts: [badHash])]))
        }
        let unsafeRevision = MLRemoteModelCatalogDocumentV3.Part(
            role: "text", revision: "t1/../x",
            artifacts: [artifact("TinyCLIPText.mlmodelc/weights.bin", revision: "t1-aaaa")])
        #expect(throws: MLRemoteModelCatalogError.invalidRevision("t1/../x")) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(catalogSequence: 1, models: [tinyModel(parts: [unsafeRevision])]))
        }
        let noArtifacts = MLRemoteModelCatalogDocumentV3.Part(role: "text", revision: "t1-aaaa", artifacts: [])
        #expect(throws: MLRemoteModelCatalogError.noArtifacts(tiny.rawValue)) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(catalogSequence: 1, models: [tinyModel(parts: [noArtifacts])]))
        }
        #expect(throws: MLModularModelCatalogError.duplicatePart("text")) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(
                    catalogSequence: 1, models: [tinyModel(parts: [textPart(), textPart()])]))
        }
        #expect(throws: MLRemoteModelCatalogError.duplicateModel(tiny.rawValue)) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(
                    catalogSequence: 1, models: [tinyModel(parts: [fullPart()]), tinyModel(parts: [fullPart()])]))
        }
        #expect(throws: MLModularModelCatalogError.noParts(tiny.rawValue)) {
            _ = try resolver.resolve(MLRemoteModelCatalogDocumentV3(catalogSequence: 1, models: [tinyModel(parts: [])]))
        }
        // A model whose parts all have an unknown role has nothing to install.
        let unknownOnly = MLRemoteModelCatalogDocumentV3.Part(
            role: "futurePart", revision: "f1-cccc",
            artifacts: [artifact("Future.mlmodelc/weights.bin", revision: "f1-cccc")])
        #expect(throws: MLModularModelCatalogError.noParts(tiny.rawValue)) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(catalogSequence: 1, models: [tinyModel(parts: [unknownOnly])]))
        }
        // The full part has the revision of its model, and no two parts have the same revision.
        #expect(throws: MLModularModelCatalogError.fullPartRevisionMismatch(tiny.rawValue)) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(
                    catalogSequence: 1, models: [tinyModel(parts: [fullPart(revision: "r2-other")])]))
        }
        #expect(throws: MLModularModelCatalogError.duplicatePartRevision("t1-aaaa")) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(
                    catalogSequence: 1, models: [tinyModel(parts: [textPart(), imagePart(revision: "t1-aaaa")])]))
        }
        #expect(throws: MLModularModelCatalogError.duplicatePartRevision("r1-full")) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(
                    catalogSequence: 1, models: [tinyModel(parts: [fullPart(), textPart(revision: "r1-full")])]))
        }
        #expect(throws: MLRemoteModelCatalogError.unsupportedSchema(2)) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(schemaVersion: 2, catalogSequence: 1, models: []))
        }
        #expect(throws: MLRemoteModelCatalogError.invalidCatalogSequence) {
            _ = try resolver.resolve(MLRemoteModelCatalogDocumentV3(catalogSequence: 0, models: []))
        }
    }

    @Test func eachRoleHasItsOwnLayoutRules() {
        // The image side never carries the tokenizer; the text side of SigLIP2 must.
        let imageWithTokenizer = MLRemoteModelCatalogDocumentV3.Part(
            role: "image", revision: "i1-bbbb",
            artifacts: [
                artifact("SigLIP2Image.mlmodelc/weights.bin", revision: "i1-bbbb", model: siglip),
                artifact("tokenizer.json", revision: "i1-bbbb", model: siglip),
            ])
        #expect(throws: MLRemoteModelCatalogError.invalidModelLayout(siglip.rawValue)) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(
                    catalogSequence: 1, models: [siglipModel(parts: [imageWithTokenizer])]))
        }
        let textWithoutTokenizer = MLRemoteModelCatalogDocumentV3.Part(
            role: "text", revision: "t1-aaaa",
            artifacts: [artifact("SigLIP2Text.mlmodelc/weights.bin", revision: "t1-aaaa", model: siglip)])
        #expect(throws: MLRemoteModelCatalogError.missingRuntimeResource("tokenizer.json")) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(
                    catalogSequence: 1, models: [siglipModel(parts: [textWithoutTokenizer])]))
        }
        let foreignHost = MLRemoteModelCatalogDocumentV3.Part(
            role: "image", revision: "i1-bbbb",
            artifacts: [
                .init(
                    path: "TinyCLIPImage.mlmodelc/weights.bin", url: URL(string: "https://example.test/x.bin")!,
                    sha256: String(repeating: "a", count: 64), bytes: 1)
            ])
        #expect(throws: MLRemoteModelCatalogError.invalidArtifactURL("https://example.test/x.bin")) {
            _ = try resolver.resolve(
                MLRemoteModelCatalogDocumentV3(catalogSequence: 1, models: [tinyModel(parts: [foreignHost])]))
        }
    }

    @Test func aPartProvidesOnlyWhatTheRecipeOffers() throws {
        let builtIn = try #require(MLModelCompatibilityRegistry.builtIn.recipe(for: "clip-dual-encoder-v1"))
        let textOnly = MLModelCompatibilityRecipe(
            key: builtIn.key, family: builtIn.family, role: builtIn.role, capabilities: [.textEmbedding],
            tokenizerID: builtIn.tokenizerID, preprocessingID: builtIn.preprocessingID,
            runtimeContract: builtIn.runtimeContract, embeddingDimension: builtIn.embeddingDimension,
            descriptorVersionRange: builtIn.descriptorVersionRange, license: builtIn.license,
            maximumArtifactBytes: builtIn.maximumArtifactBytes, relevancePolicy: builtIn.relevancePolicy,
            localizedMetadata: builtIn.localizedMetadata, estimatedInstalledBytes: builtIn.estimatedInstalledBytes)
        let resolver = MLRemoteModelCatalogResolver(
            trustedCatalog: MLModelCatalog(entries: [], mlFeatures: .none), allowedBaseURL: baseURL,
            compatibilityRegistry: MLModelCompatibilityRegistry(recipes: [textOnly]))
        let withImage = tinyModel(parts: [fullPart(), imagePart()], capabilities: ["textEmbedding"])
        #expect(throws: MLModularModelCatalogError.partCapabilityNotInRecipe(model: tiny.rawValue, role: "image")) {
            _ = try resolver.resolve(MLRemoteModelCatalogDocumentV3(catalogSequence: 1, models: [withImage]))
        }

        let entry = try #require(
            resolver.resolve(
                MLRemoteModelCatalogDocumentV3(
                    catalogSequence: 1,
                    models: [tinyModel(parts: [fullPart(), textPart()], capabilities: ["textEmbedding"])])
            ).models.first)
        #expect(entry.parts.first { $0.role == .full }?.capabilities == [.textEmbedding])
        // A dedicated part is preferred even when the full part provides the same single capability.
        #expect(try entry.partsToInstall(providing: [.textEmbedding], installed: []).map(\.role) == [.text])
        // The full part does not cover a need that the recipe lacks.
        #expect(throws: MLModularModelCatalogError.missingPart(model: tiny.rawValue, capability: "imageEmbedding")) {
            _ = try entry.partsToInstall(providing: [.imageEmbedding], installed: [])
        }
    }

    @Test func aModelOfAnUnknownFamilyIsSkippedAndTheKnownModelsStay() throws {
        let future = tinyModel(parts: [fullPart()], id: MLModelID("future-model"), compatibilityKey: "future-v9")
        let catalog = try resolver.resolve(
            MLRemoteModelCatalogDocumentV3(catalogSequence: 1, models: [future, tinyModel(parts: [fullPart()])]))

        #expect(catalog.models.map(\.id) == [tiny])
    }

    @Test func theFullPartPlanEqualsThePlanOfThePairedCurrentDocument() throws {
        let artifacts = fullPart().artifacts
        let current = try resolver.resolve(
            MLRemoteModelCatalogDocumentV2(
                catalogSequence: 7,
                models: [
                    .init(
                        id: tiny, compatibilityKey: "clip-dual-encoder-v1", releaseSequence: 1, revision: "r1-full",
                        descriptor: .init(identifier: tiny.rawValue, version: 1, embeddingDimension: 512),
                        sourceRevision: String(repeating: "b", count: 40), licenseIdentifier: "MIT",
                        role: "dualEncoder", capabilities: ["imageEmbedding", "textEmbedding"], artifacts: artifacts)
                ]))
        let modular = try resolver.resolve(
            MLRemoteModelCatalogDocumentV3(catalogSequence: 7, models: [tinyModel(parts: [fullPart(), textPart()])]))

        let full = try #require(modular.models.first?.parts.first { $0.role == .full })
        #expect(full.plan == current.entry(for: tiny)?.downloadPlan)
    }

    // MARK: Fixtures

    private func tinyModel(
        parts: [MLRemoteModelCatalogDocumentV3.Part],
        id: MLModelID? = nil,
        compatibilityKey: String = "clip-dual-encoder-v1",
        capabilities: [String] = ["imageEmbedding", "textEmbedding"]
    ) -> MLRemoteModelCatalogDocumentV3.Model {
        model(
            id: id ?? tiny, compatibilityKey: compatibilityKey, dimension: 512, license: "MIT", parts: parts,
            capabilities: capabilities)
    }

    private func siglipModel(parts: [MLRemoteModelCatalogDocumentV3.Part]) -> MLRemoteModelCatalogDocumentV3.Model {
        model(
            id: siglip, compatibilityKey: "siglip-dual-encoder-v1", dimension: 768, license: "Apache-2.0",
            parts: parts)
    }

    private func model(
        id: MLModelID, compatibilityKey: String, dimension: Int, license: String,
        parts: [MLRemoteModelCatalogDocumentV3.Part],
        capabilities: [String] = ["imageEmbedding", "textEmbedding"]
    ) -> MLRemoteModelCatalogDocumentV3.Model {
        .init(
            id: id, compatibilityKey: compatibilityKey, releaseSequence: 1, revision: "r1-full",
            descriptor: .init(identifier: id.rawValue, version: 1, embeddingDimension: dimension),
            sourceRevision: String(repeating: "b", count: 40), licenseIdentifier: license,
            role: "dualEncoder", capabilities: capabilities, parts: parts)
    }

    private func fullPart(revision: String = "r1-full") -> MLRemoteModelCatalogDocumentV3.Part {
        .init(
            role: "full", revision: revision,
            artifacts: [artifact("TinyCLIP.mlmodelc/weights.bin", revision: revision, bytes: 40)])
    }

    private func textPart(revision: String = "t1-aaaa") -> MLRemoteModelCatalogDocumentV3.Part {
        .init(
            role: "text", revision: revision,
            artifacts: [artifact("TinyCLIPText.mlmodelc/weights.bin", revision: revision, bytes: 10)])
    }

    private func imagePart(revision: String = "i1-bbbb") -> MLRemoteModelCatalogDocumentV3.Part {
        .init(
            role: "image", revision: revision,
            artifacts: [artifact("TinyCLIPImage.mlmodelc/weights.bin", revision: revision, bytes: 30)])
    }

    private func artifact(
        _ path: String, revision: String, model: MLModelID? = nil, bytes: Int64 = 1,
        sha256: String = String(repeating: "a", count: 64)
    ) -> MLRemoteModelCatalogDocument.Artifact {
        .init(
            path: path,
            url: baseURL.appendingPathComponent("\((model ?? tiny).rawValue)/\(revision)/\(path)"),
            sha256: sha256, bytes: bytes)
    }
}
