#!/usr/bin/env swift
import CryptoKit
import Foundation

private struct CatalogArtifact: Codable, Equatable {
    let path: String
    let url: URL
    let sha256: String
    let bytes: Int64
}

private struct CatalogQualification: Codable, Equatable {
    let artifactRevision: String
    let hardwareModel: String
    let osVersion: String
    let peakResidentBytes: Int64
    let imageP95Milliseconds: Double
    let textP95Milliseconds: Double
    let reachedSeriousThermalState: Bool
    let neuralEngineExecutionVerified: Bool
    let passed: Bool

    init?(validated qualification: Qualification) {
        // Existing readers require a text time whenever the catalog includes this summary.
        guard let textTime = qualification.textP95Milliseconds else { return nil }
        artifactRevision = qualification.artifactRevision
        hardwareModel = qualification.hardwareModel
        osVersion = qualification.osVersion
        peakResidentBytes = qualification.peakResidentBytes
        imageP95Milliseconds = qualification.imageP95Milliseconds
        textP95Milliseconds = textTime
        reachedSeriousThermalState = qualification.reachedSeriousThermalState
        neuralEngineExecutionVerified = qualification.neuralEngineExecutionVerified
        passed = true
    }
}

private struct CatalogModelV1: Codable, Equatable {
    let id: String
    let revision: String
    let artifacts: [CatalogArtifact]
    let qualification: CatalogQualification?
}

private struct CatalogV1: Codable, Equatable {
    let schemaVersion: Int
    let models: [CatalogModelV1]
    let mlFeatures: [String: MLFeatureEntry]?

    init(models: [CatalogModelV1], mlFeatures: [String: MLFeatureEntry]? = nil) {
        schemaVersion = 1
        self.models = models
        self.mlFeatures = mlFeatures
    }
}

private struct CatalogModelV2: Codable, Equatable {
    enum Availability: String, Codable {
        case active
        case retired
    }

    struct Descriptor: Codable, Equatable {
        let identifier: String
        let version: Int
        let embeddingDimension: Int
    }

    let id: String
    let availability: Availability?
    let compatibilityKey: String
    let releaseSequence: UInt64
    let revision: String
    let descriptor: Descriptor
    let sourceRevision: String
    let licenseIdentifier: String
    let role: String
    let capabilities: [String]
    let artifacts: [CatalogArtifact]
    let qualification: CatalogQualification?

    init(
        id: String,
        availability: Availability? = nil,
        compatibilityKey: String,
        releaseSequence: UInt64,
        revision: String,
        descriptor: Descriptor,
        sourceRevision: String,
        licenseIdentifier: String,
        role: String,
        capabilities: [String],
        artifacts: [CatalogArtifact],
        qualification: CatalogQualification?
    ) {
        self.id = id
        self.availability = availability
        self.compatibilityKey = compatibilityKey
        self.releaseSequence = releaseSequence
        self.revision = revision
        self.descriptor = descriptor
        self.sourceRevision = sourceRevision
        self.licenseIdentifier = licenseIdentifier
        self.role = role
        self.capabilities = capabilities
        self.artifacts = artifacts
        self.qualification = qualification
    }
}

private struct CatalogV2: Codable, Equatable {
    let schemaVersion: Int
    let catalogSequence: UInt64
    let models: [CatalogModelV2]
    let mlFeatures: [String: MLFeatureEntry]?

    init(catalogSequence: UInt64, models: [CatalogModelV2], mlFeatures: [String: MLFeatureEntry]? = nil) {
        schemaVersion = 2
        self.catalogSequence = catalogSequence
        self.models = models
        self.mlFeatures = mlFeatures
    }
}

/// One part of a model in the modular catalog. The `full` part is the artifact set of catalog-v2, unchanged.
private struct CatalogPart: Codable, Equatable {
    let role: String
    let revision: String
    let artifacts: [CatalogArtifact]
}

private struct CatalogModelV3: Codable, Equatable {
    let id: String
    let availability: CatalogModelV2.Availability?
    let compatibilityKey: String
    let releaseSequence: UInt64
    let revision: String
    let descriptor: CatalogModelV2.Descriptor
    let sourceRevision: String
    let licenseIdentifier: String
    let role: String
    let capabilities: [String]
    let qualification: CatalogQualification?
    let parts: [CatalogPart]

    /// The modular entry of a catalog-v2 model: every field of the current entry, and its artifacts as the `full` part.
    init(_ model: CatalogModelV2, extraParts: [CatalogPart]) {
        id = model.id
        availability = model.availability
        compatibilityKey = model.compatibilityKey
        releaseSequence = model.releaseSequence
        revision = model.revision
        descriptor = model.descriptor
        sourceRevision = model.sourceRevision
        licenseIdentifier = model.licenseIdentifier
        role = model.role
        capabilities = model.capabilities
        qualification = model.qualification
        parts = ([CatalogPart(role: "full", revision: model.revision, artifacts: model.artifacts)] + extraParts)
            .sorted { $0.role < $1.role }
    }
}

private struct CatalogV3: Codable, Equatable {
    let schemaVersion: Int
    let catalogSequence: UInt64
    let models: [CatalogModelV3]
    let mlFeatures: [String: MLFeatureEntry]?

    init(catalogSequence: UInt64, models: [CatalogModelV3], mlFeatures: [String: MLFeatureEntry]? = nil) {
        schemaVersion = 3
        self.catalogSequence = catalogSequence
        self.models = models
        self.mlFeatures = mlFeatures
    }
}

/// Measured agreement of the vectors of a part with the full package (see Tools/MLModels/README.md for the thresholds).
private struct PartParity: Codable, Equatable {
    let queryCorpusRevision: String
    let modelClass: String
    let queryCount: Int
    let languageGroups: Int
    let minimumCosine: Double
    let top1Agreement: Double
    let meanTop10Overlap: Double
    let worstGroupTop10Overlap: Double
}

/// `part-manifest.json` of a part directory (`--part ID:ROLE=DIR`): which model and role the directory holds, where
/// the converted files come from, and the measured agreement of the part's vectors with the full package.
/// `conversionSource` (`<repository>@<commit>`) names the source of the conversion when it differs from the source
/// revision of the release manifest; `sourceRevision` is then the commit of that source.
private struct PartManifest: Decodable {
    let schemaVersion: Int
    let modelID: String
    let role: String
    let sourceRevision: String
    let conversionSource: String?
    let parity: PartParity
}

/// What the release records about a part that this run supplied.
private struct PartEvidence: Codable, Equatable {
    let modelID: String
    let role: String
    let revision: String
    let sourceRevision: String
    let conversionSource: String?
    let parity: PartParity
}

/// `part-evidence-v1.json` of a release: the evidence of every part that the run supplied, and the parts that it carried
/// over unchanged from the previous modular catalog. `release` is the pair ID of the release that holds the file, and
/// each carried part names the release (`evidenceRelease`) whose file holds its evidence.
private struct PartEvidenceBundle: Codable {
    struct Carried: Codable {
        let modelID: String
        let role: String
        let revision: String
        let evidenceRelease: String
        /// Hash and size of the evidence file of `evidenceRelease`, so that the publication can check it.
        let evidenceSHA256: String
        let evidenceBytes: Int64
    }

    let schemaVersion: Int
    let release: String
    /// The release of the previous modular catalog that this run builds on; absent for the first modular release.
    let previousRelease: String?
    let parts: [PartEvidence]
    let carried: [Carried]
}

private struct PartInput {
    let modelID: String
    let role: String
    let directory: URL
}

/// One entry of the optional `mlFeatures` map. The catalog holds only data about ML models and ML features; sharing,
/// family, plans, prices and entitlements never belong there.
private struct MLFeatureEntry: Codable, Equatable {
    let state: String
    let notice: [String: String]?
}

private struct MLFeaturesManifest: Decodable {
    let schemaVersion: Int
    let mlFeatures: [String: MLFeatureEntry]
}

private struct Qualification: Codable {
    struct Gates: Codable {
        let sourceCoreMLNumerics: Bool
        let tokenizerCompatibility: Bool?
        let searchQuality: Bool?
        let modelTokenizerPair: Bool?
        let faceQuality: Bool?
        let licenseAndProvenance: Bool
        let artifactSizeAndDisk: Bool
        let runtimeMacOS: Bool
        let runtimeIOSPhysical: Bool
    }

    let schemaVersion: Int
    let modelID: String
    let sourceRevision: String
    let artifactRevision: String
    let converterRevision: String
    let qualificationCorpusRevision: String
    let xcodeBuild: String
    let coremltoolsVersion: String
    let hardwareModel: String
    let osVersion: String
    let peakResidentBytes: Int64
    let imageP95Milliseconds: Double
    let textP95Milliseconds: Double?
    let reachedSeriousThermalState: Bool
    let neuralEngineExecutionVerified: Bool
    let gates: Gates

    func passes(for role: String) -> Bool {
        guard gates.sourceCoreMLNumerics, gates.licenseAndProvenance, gates.artifactSizeAndDisk,
            gates.runtimeMacOS, gates.runtimeIOSPhysical
        else { return false }
        switch role {
        case "dualEncoder":
            return gates.searchQuality == true && gates.tokenizerCompatibility == true
                && gates.modelTokenizerPair == true && (textP95Milliseconds ?? 0) > 0 && gates.faceQuality == nil
        case "regionEmbedder":
            return gates.faceQuality == true && gates.searchQuality == nil && gates.tokenizerCompatibility == nil
                && gates.modelTokenizerPair == nil && textP95Milliseconds == nil
        default:
            return false
        }
    }
}

private struct ArtifactManifest: Decodable {
    struct File: Decodable {
        let path: String
        let bytes: Int64
        let sha256: String
    }

    let schemaVersion: Int
    let revision: String
    let tools: [String: String]
    let files: [File]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case revision, tools, files
    }
}

private struct ReleaseManifest: Decodable {
    let schemaVersion: Int
    let modelID: String
    let compatibilityKey: String
    let sourceRevision: String
    let descriptorVersion: Int
    let embeddingDimension: Int
    let role: String
    let capabilities: [String]
    let licenseIdentifier: String
}

private struct ReleaseEvidence: Codable {
    struct Rights: Codable {
        let productUse: Bool
        let commercialUse: Bool
        let modification: Bool
        let formatConversion: Bool
        let redistribution: Bool
        let appStoreDistribution: Bool

        var allGranted: Bool {
            productUse && commercialUse && modification && formatConversion
                && redistribution && appStoreDistribution
        }
    }

    let schemaVersion: Int
    let modelID: String
    let sourceRevision: String
    let sourceURL: URL
    let licenseIdentifier: String
    let licenseURL: URL
    let noticeSHA256: String
    let rights: Rights
}

private struct ReleaseEvidenceBundle: Encodable {
    let schemaVersion = 1
    let models: [ReleaseEvidence]
}

private struct ReleaseProvenance: Encodable {
    struct Entry: Encodable {
        let id: String
        let availability: CatalogModelV2.Availability?
        let compatibilityKey: String
        let sourceRevision: String
        let artifactRevision: String
        let artifacts: [CatalogArtifact]
        let qualification: CatalogQualification?
        /// The text and image parts of a modular run; absent otherwise, so a run without the flag is unchanged.
        let parts: [CatalogPart]?
    }

    let schemaVersion = 1
    let repositoryRevision: String
    let releasedAt: String
    let catalogSequence: UInt64
    let models: [Entry]
}

private struct SPDXDocument: Encodable {
    struct Package: Encodable {
        private enum CodingKeys: String, CodingKey {
            case spdxID = "SPDXID"
            case name
            case versionInfo
            case downloadLocation
            case filesAnalyzed
            case licenseConcluded
            case licenseDeclared
            case copyrightText
        }

        let spdxID: String
        let name: String
        let versionInfo: String
        let downloadLocation: String
        let filesAnalyzed = false
        let licenseConcluded: String
        let licenseDeclared: String
        let copyrightText = "NOASSERTION"
    }

    let spdxVersion = "SPDX-2.3"
    let dataLicense = "CC0-1.0"
    let spdxID = "SPDXRef-DOCUMENT"
    let name: String
    let documentNamespace: String
    let creationInfo: [String: AnyEncodable]
    let packages: [Package]

    private enum CodingKeys: String, CodingKey {
        case spdxVersion
        case dataLicense
        case spdxID = "SPDXID"
        case name
        case documentNamespace
        case creationInfo
        case packages
    }
}

private struct ReleasePairManifest: Codable {
    struct File: Codable {
        let path: String
        let sha256: String
        let bytes: Int64
    }

    struct ModelRevision: Codable {
        let id: String
        let revision: String
        let availability: CatalogModelV2.Availability?
    }

    let schemaVersion: Int
    let catalogSequence: UInt64
    let repositoryRevision: String
    let releasedAt: String
    let files: [File]
    let models: [ModelRevision]

    init(
        catalogSequence: UInt64,
        repositoryRevision: String,
        releasedAt: String,
        files: [File],
        models: [ModelRevision]
    ) {
        schemaVersion = 1
        self.catalogSequence = catalogSequence
        self.repositoryRevision = repositoryRevision
        self.releasedAt = releasedAt
        self.files = files
        self.models = models
    }
}

private struct ActivePairObject: Codable, Equatable {
    let name: String
    let path: String
    let sha256: String
    let bytes: Int64
}

private struct ActivePairPayload: Codable, Equatable {
    let schemaVersion: Int
    let pairID: String
    let catalogSequence: UInt64
    let objects: [ActivePairObject]

    init(schemaVersion: Int = 1, pairID: String, catalogSequence: UInt64, objects: [ActivePairObject]) {
        self.schemaVersion = schemaVersion
        self.pairID = pairID
        self.catalogSequence = catalogSequence
        self.objects = objects
    }
}

private struct ActivePairPointer: Codable, Equatable {
    let payload: ActivePairPayload
    let signature: String
    let algorithm: String
}

/// `ml-catalog-keys.json`, the keys that apps accept. Same rules as `MLCatalogTrustedKeys` in the app: a key with
/// `documents` verifies only those SHA-256 values, and a key of an unknown algorithm verifies nothing.
private struct TrustedKeyList: Decodable {
    struct Entry: Decodable {
        let algorithm: String
        let publicKey: String
        let documents: [String]?
    }

    let schemaVersion: Int
    let keys: [Entry]

    /// The app rejects the whole list when a key of a known algorithm is invalid, and so does this tool. A key of an
    /// unknown algorithm stays skipped.
    var holdsOnlyValidKnownKeys: Bool {
        keys.allSatisfy { entry in
            let publicKey = Data(base64Encoded: entry.publicKey) ?? Data()
            switch entry.algorithm {
            case "ed25519": return (try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey)) != nil
            case "ml-dsa-87": return (try? MLDSA87.PublicKey(rawRepresentation: publicKey)) != nil
            default: return true
            }
        }
    }

    func isValidSignature(_ signature: Data, algorithm: String, for document: Data) -> Bool {
        let digest = sha256(document)
        return keys.contains { entry in
            guard entry.algorithm == algorithm, entry.documents?.contains(digest) ?? true,
                let publicKey = Data(base64Encoded: entry.publicKey)
            else { return false }
            switch algorithm {
            case "ed25519":
                return (try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey))?
                    .isValidSignature(signature, for: document) ?? false
            case CatalogSigner.algorithm:
                return (try? MLDSA87.PublicKey(rawRepresentation: publicKey))?
                    .isValidSignature(signature, for: document) ?? false
            default:
                return false
            }
        }
    }

    /// A detached signature file holds `{"algorithm": ..., "signature": base64}`, or 64 raw legacy Ed25519 bytes.
    func isValidDetachedSignature(_ file: Data, for document: Data) -> Bool {
        if file.count == 64 { return isValidSignature(file, algorithm: "ed25519", for: document) }
        guard let detached = try? JSONDecoder().decode(DetachedSignature.self, from: file),
            let signature = Data(base64Encoded: detached.signature)
        else { return false }
        return isValidSignature(signature, algorithm: detached.algorithm, for: document)
    }
}

private struct DetachedSignature: Codable {
    let algorithm: String
    let signature: String
}

/// Signs with the ML-DSA-87 key of a 32-byte seed whose public key the trusted key list holds without a document limit.
private struct CatalogSigner {
    static let algorithm = "ml-dsa-87"
    let mlDSA: MLDSA87.PrivateKey

    init(seed: URL, trustedKeys: TrustedKeyList) throws {
        let seedData = try Data(contentsOf: seed)
        guard seedData.count == 32, let key = try? MLDSA87.PrivateKey(seedRepresentation: seedData, publicKey: nil)
        else {
            throw ReleaseError.invalid("The signing seed must contain exactly 32 raw ML-DSA-87 seed bytes")
        }
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        guard
            trustedKeys.keys.contains(where: {
                $0.algorithm == Self.algorithm && $0.publicKey == publicKey && $0.documents == nil
            })
        else {
            throw ReleaseError.invalid("The signing key is not in the trusted catalog key list")
        }
        self.mlDSA = key
    }

    func signature(for data: Data) throws -> Data { try mlDSA.signature(for: data) }

    func detachedSignature(for data: Data) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(
            DetachedSignature(algorithm: Self.algorithm, signature: try signature(for: data).base64EncodedString()))
    }
}

private struct AnyEncodable: Encodable {
    private let encodeValue: (Encoder) throws -> Void

    init<T: Encodable>(_ value: T) {
        encodeValue = value.encode
    }

    func encode(to encoder: Encoder) throws {
        try encodeValue(encoder)
    }
}

private struct PreparedArtifact {
    let catalog: CatalogArtifact
    let source: URL
}

private struct PreparedPart {
    let catalog: CatalogPart
    let artifacts: [PreparedArtifact]
    let evidence: PartEvidence
}

private struct PreparedModel {
    let v1: CatalogModelV1?
    let v2: CatalogModelV2
    let artifacts: [PreparedArtifact]
    let parts: [PreparedPart]
    let qualification: Qualification
    let evidence: ReleaseEvidence
    let notice: String
}

private struct ModelInput {
    let id: String
    let directory: URL
}

private struct RetiredModelsManifest: Decodable {
    let schemaVersion: Int
    let modelIDs: [String]
}

private struct Options {
    let signingSeed: URL
    let trustedKeys: TrustedKeyList
    let output: URL
    let bucket: String
    let rcloneRemote: String
    let baseURL: URL
    let candidateRoot: URL
    let evidenceDirectory: URL
    let qualificationDirectory: URL
    let noticesDirectory: URL
    let repositoryRevision: String
    let releasedAt: String
    let catalogSequence: UInt64
    let previousCatalogV1: URL?
    let previousSignatureV1: URL?
    let previousCatalogV2: URL?
    let previousSignatureV2: URL?
    let retiredModelsManifest: URL?
    let mlFeaturesManifest: URL?
    let allowUnchangedCandidate: Bool
    let allowEmptyV1: Bool
    /// Also writes the modular catalog, its signature and its own pointer `active-v3.json`.
    let modularCatalog: Bool
    let parts: [PartInput]
    let previousCatalogV3: URL?
    let previousSignatureV3: URL?
    let previousPartEvidence: URL?
    let previousPointerV3: URL?
    let models: [ModelInput]
    let recipes: [String: CompatibilityRecipe]
    let strictReaders: [StrictReader]
}

private struct CompatibilityRecipe {
    let key: String
    let descriptorVersions: ClosedRange<Int>
    let embeddingDimension: Int
    let role: String
    let capabilities: Set<String>
    let requiredRuntimeResources: Set<String>
    let maximumBytes: Int64
    let maximumFileBytes: Int64
    let license: String
    /// `large` (a multilingual model) or `small`: a part manifest must name the class of its recipe.
    let modelClass: String
}

private enum CatalogChannel: String, CaseIterable {
    case production
    case preview
}

/// An app generation that rejects a whole catalog with an unknown recipe and drops retired models.
private struct StrictReader: Decodable {
    let apps: String
    let recipes: [String]
}

/// `Tools/MLModels/catalog-compatibility.json`. A package test keeps its recipes equal to the
/// app's `MLModelCompatibilityRegistry`.
private struct CompatibilityFile: Decodable {
    struct Recipe: Decodable {
        let key: String
        let minimumDescriptorVersion: Int
        let maximumDescriptorVersion: Int
        let embeddingDimension: Int
        let role: String
        let capabilities: [String]
        let requiredRuntimeResources: [String]
        let maximumBytes: Int64
        let maximumFileBytes: Int64
        let license: String
        let modelClass: String
    }

    let schemaVersion: Int
    let recipes: [Recipe]
    let strictReaders: [String: [StrictReader]]
}

private let defaultTrustedKeysFile = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Packages/EncryptedMemoriesKit/Sources/MLSearchAppleAdapter/Resources/ml-catalog-keys.json")

private let defaultCompatibilityFile = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Tools/MLModels/catalog-compatibility.json")

/// Roles of the parts that a candidate supplies. The `full` part is never supplied: it is the artifact set of catalog-v2.
private let partRoles: Set<String> = ["text", "image"]

/// What a part must show against the full package. A large (multilingual) model needs a broad query set; a small
/// model that supports one language needs fewer queries. The manifest names its class; a missing class is refused.
private let partParityClasses: [String: (queries: Int, languageGroups: Int)] = [
    "large": (150, 12),
    "small": (50, 1),
]
private let minimumPartCosine = 0.99
private let minimumPartTop1Agreement = 0.95
private let minimumPartTop10Overlap = 0.97
private let minimumPartWorstGroupOverlap = 0.93

private func partParityPasses(_ parity: PartParity, rule: (queries: Int, languageGroups: Int)) -> Bool {
    let measures = [parity.minimumCosine, parity.top1Agreement, parity.meanTop10Overlap, parity.worstGroupTop10Overlap]
    return isImmutableRevision(parity.queryCorpusRevision)
        && parity.queryCount >= rule.queries
        && parity.languageGroups >= rule.languageGroups
        && measures.allSatisfy { (0...1).contains($0) }
        && parity.minimumCosine >= minimumPartCosine
        && parity.top1Agreement >= minimumPartTop1Agreement
        && parity.meanTop10Overlap >= minimumPartTop10Overlap
        && parity.worstGroupTop10Overlap >= minimumPartWorstGroupOverlap
        && parity.worstGroupTop10Overlap <= parity.meanTop10Overlap
}

/// The commit of a conversion source `<repository>@<commit>`, or nil when the text has another form.
private func conversionSourceCommit(_ source: String) -> String? {
    guard let at = source.lastIndex(of: "@") else { return nil }
    let repository = source[..<at]
    let commit = String(source[source.index(after: at)...])
    guard
        repository.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression)
            != nil,
        isImmutableRevision(commit)
    else { return nil }
    return commit
}

private let legacyCompatibilityKeys: [String: String] = [
    "tinyclip-vit-40m-32-text-19m": "clip-dual-encoder-v1",
    "siglip2-base-patch16-256": "siglip-dual-encoder-v1",
]

private let legacySourceRevisions: [String: String] = [
    "tinyclip-vit-40m-32-text-19m": "95ec8197b3f2fe7f747865c61ca556cf0768b2f7",
    "siglip2-base-patch16-256": "3f9f96cb90da5dbc758b01813f2f6f1aee24c1ab",
]

private enum ReleaseError: Error, CustomStringConvertible {
    case usage
    case invalid(String)
    case missing(URL)

    var description: String {
        switch self {
        case .usage:
            return
                "Usage: prepare-ml-model-release.swift --signing-seed PATH --output DIR --bucket NAME --base-url URL --candidate-root DIR --evidence-dir DIR --qualification-dir DIR --notices-dir DIR --repository-revision SHA --released-at ISO8601 --catalog-sequence NUMBER [--model ID=DIR ...] [--retired-models FILE] [--ml-features FILE] [--previous-catalog-v1 FILE --previous-signature-v1 FILE [--previous-catalog-v2 FILE --previous-signature-v2 FILE [--previous-catalog-v3 FILE --previous-signature-v3 FILE --previous-pointer-v3 FILE [--previous-part-evidence FILE]]]] [--modular-catalog] [--rclone-remote NAME] [--channel production|preview] [--compatibility FILE] [--trusted-keys FILE] [--allow-unchanged-candidate] [--allow-empty-v1]"
        case .invalid(let reason):
            return reason
        case .missing(let url):
            return "Missing required file: \(url.path)"
        }
    }
}

private func parseOptions() throws -> Options {
    var values: [String: String] = [:]
    var models: [ModelInput] = []
    var parts: [PartInput] = []
    var allowUnchangedCandidate = false
    var allowEmptyV1 = false
    var modularCatalog = false
    var index = 1
    let allowed = Set([
        "--signing-seed", "--trusted-keys", "--output", "--bucket", "--rclone-remote", "--base-url",
        "--candidate-root", "--evidence-dir", "--qualification-dir", "--notices-dir",
        "--repository-revision", "--released-at", "--catalog-sequence",
        "--retired-models", "--ml-features",
        "--previous-catalog-v1", "--previous-signature-v1", "--previous-catalog-v2",
        "--previous-signature-v2", "--previous-catalog-v3", "--previous-signature-v3", "--previous-part-evidence",
        "--previous-pointer-v3",
        "--allow-empty-v1", "--channel", "--compatibility",
    ])

    while index < CommandLine.arguments.count {
        let key = CommandLine.arguments[index]
        if key == "--allow-unchanged-candidate" {
            guard !allowUnchangedCandidate else { throw ReleaseError.invalid("Duplicate option: \(key)") }
            allowUnchangedCandidate = true
            index += 1
            continue
        }
        if key == "--allow-empty-v1" {
            guard !allowEmptyV1 else { throw ReleaseError.invalid("Duplicate option: \(key)") }
            allowEmptyV1 = true
            index += 1
            continue
        }
        if key == "--modular-catalog" {
            guard !modularCatalog else { throw ReleaseError.invalid("Duplicate option: \(key)") }
            modularCatalog = true
            index += 1
            continue
        }
        guard index + 1 < CommandLine.arguments.count else { throw ReleaseError.usage }
        let value = CommandLine.arguments[index + 1]
        if key == "--part" {
            guard let separator = value.firstIndex(of: "="),
                let colon = value[..<separator].firstIndex(of: ":")
            else { throw ReleaseError.usage }
            let id = String(value[..<colon])
            let role = String(value[value.index(after: colon)..<separator])
            let path = String(value[value.index(after: separator)...])
            guard isSafeModelID(id), partRoles.contains(role), !path.isEmpty else { throw ReleaseError.usage }
            parts.append(PartInput(modelID: id, role: role, directory: URL(fileURLWithPath: path, isDirectory: true)))
        } else if key == "--model" {
            guard let separator = value.firstIndex(of: "=") else { throw ReleaseError.usage }
            let id = String(value[..<separator])
            let path = String(value[value.index(after: separator)...])
            guard isSafeModelID(id), !path.isEmpty else { throw ReleaseError.usage }
            models.append(ModelInput(id: id, directory: URL(fileURLWithPath: path, isDirectory: true)))
        } else {
            guard allowed.contains(key) else { throw ReleaseError.invalid("Unknown option: \(key)") }
            guard values[key] == nil else { throw ReleaseError.invalid("Duplicate option: \(key)") }
            values[key] = value
        }
        index += 2
    }

    guard let signingSeed = values["--signing-seed"],
        let output = values["--output"],
        let bucket = values["--bucket"], !bucket.isEmpty,
        let base = values["--base-url"],
        let baseURL = URL(string: base),
        let candidateRoot = values["--candidate-root"],
        let evidenceDirectory = values["--evidence-dir"],
        let qualificationDirectory = values["--qualification-dir"],
        let noticesDirectory = values["--notices-dir"],
        let repositoryRevision = values["--repository-revision"],
        let releasedAt = values["--released-at"],
        let rawSequence = values["--catalog-sequence"],
        let catalogSequence = UInt64(rawSequence), catalogSequence > 0
    else { throw ReleaseError.usage }

    guard baseURL.scheme == "https",
        baseURL.user == nil,
        baseURL.password == nil,
        baseURL.query == nil,
        baseURL.fragment == nil,
        baseURL.absoluteString.hasSuffix("/models/")
    else {
        throw ReleaseError.invalid("--base-url must be an HTTPS URL ending in /models/")
    }
    guard isImmutableRevision(repositoryRevision) else {
        throw ReleaseError.invalid("--repository-revision must be a lowercase 40- or 64-character revision")
    }
    guard ISO8601DateFormatter().date(from: releasedAt) != nil else {
        throw ReleaseError.invalid("--released-at must be an ISO 8601 timestamp")
    }
    guard Set(models.map(\.id)).count == models.count else {
        throw ReleaseError.invalid("Every --model ID must be unique")
    }
    guard parts.isEmpty || modularCatalog else {
        throw ReleaseError.invalid("--part needs --modular-catalog")
    }
    guard Set(parts.map { "\($0.modelID):\($0.role)" }).count == parts.count,
        parts.allSatisfy({ part in models.contains { $0.id == part.modelID } })
    else {
        throw ReleaseError.invalid("Every --part must be unique and belong to a --model of this run")
    }

    let candidateRootURL = URL(fileURLWithPath: candidateRoot, isDirectory: true)
    let retiredModelsManifest =
        values["--retired-models"]
        .map(URL.init(fileURLWithPath:))
        ?? (FileManager.default.fileExists(
            atPath: candidateRootURL.appendingPathComponent("retired-models.json").path
        ) ? candidateRootURL.appendingPathComponent("retired-models.json") : nil)
    let mlFeaturesManifest =
        values["--ml-features"]
        .map(URL.init(fileURLWithPath:))
        ?? (FileManager.default.fileExists(
            atPath: candidateRootURL.appendingPathComponent("ml-features.json").path
        ) ? candidateRootURL.appendingPathComponent("ml-features.json") : nil)
    guard !models.isEmpty || retiredModelsManifest != nil || mlFeaturesManifest != nil else {
        throw ReleaseError.usage
    }

    let hasPreviousCatalogV1 = values["--previous-catalog-v1"] != nil
    let hasPreviousSignatureV1 = values["--previous-signature-v1"] != nil
    let hasPreviousCatalogV2 = values["--previous-catalog-v2"] != nil
    let hasPreviousSignatureV2 = values["--previous-signature-v2"] != nil
    let hasPreviousCatalogV3 = values["--previous-catalog-v3"] != nil
    let hasPreviousSignatureV3 = values["--previous-signature-v3"] != nil
    guard hasPreviousCatalogV1 == hasPreviousSignatureV1,
        hasPreviousCatalogV2 == hasPreviousSignatureV2,
        !hasPreviousCatalogV2 || hasPreviousCatalogV1,
        hasPreviousCatalogV3 == hasPreviousSignatureV3
    else {
        throw ReleaseError.invalid("Previous catalogs require their matching detached signatures")
    }
    guard !hasPreviousCatalogV3 || modularCatalog else {
        throw ReleaseError.invalid("--previous-catalog-v3 needs --modular-catalog")
    }
    guard values["--previous-part-evidence"] == nil || hasPreviousCatalogV3 else {
        throw ReleaseError.invalid("--previous-part-evidence needs --previous-catalog-v3")
    }
    guard hasPreviousCatalogV3 == (values["--previous-pointer-v3"] != nil) else {
        throw ReleaseError.invalid("--previous-catalog-v3 and --previous-pointer-v3 belong together")
    }
    guard !hasPreviousCatalogV3 || hasPreviousCatalogV2 else {
        throw ReleaseError.invalid("--previous-catalog-v3 needs the previous V2 catalog with its signature")
    }
    guard let channel = CatalogChannel(rawValue: values["--channel"] ?? CatalogChannel.production.rawValue) else {
        throw ReleaseError.invalid("--channel must be production or preview")
    }
    let compatibility = try loadCompatibility(
        values["--compatibility"].map(URL.init(fileURLWithPath:)) ?? defaultCompatibilityFile,
        channel: channel
    )

    let trustedKeys = try load(
        TrustedKeyList.self,
        from: values["--trusted-keys"].map(URL.init(fileURLWithPath:)) ?? defaultTrustedKeysFile
    )
    guard trustedKeys.schemaVersion == 1 else { throw ReleaseError.invalid("Unsupported trusted catalog key list") }
    guard trustedKeys.holdsOnlyValidKnownKeys else {
        throw ReleaseError.invalid("The trusted catalog key list holds an invalid key of a known algorithm")
    }

    return Options(
        signingSeed: URL(fileURLWithPath: signingSeed),
        trustedKeys: trustedKeys,
        output: URL(fileURLWithPath: output, isDirectory: true),
        bucket: bucket,
        rcloneRemote: values["--rclone-remote"] ?? "r2",
        baseURL: baseURL,
        candidateRoot: candidateRootURL,
        evidenceDirectory: URL(fileURLWithPath: evidenceDirectory, isDirectory: true),
        qualificationDirectory: URL(fileURLWithPath: qualificationDirectory, isDirectory: true),
        noticesDirectory: URL(fileURLWithPath: noticesDirectory, isDirectory: true),
        repositoryRevision: repositoryRevision,
        releasedAt: releasedAt,
        catalogSequence: catalogSequence,
        previousCatalogV1: values["--previous-catalog-v1"].map(URL.init(fileURLWithPath:)),
        previousSignatureV1: values["--previous-signature-v1"].map(URL.init(fileURLWithPath:)),
        previousCatalogV2: values["--previous-catalog-v2"].map(URL.init(fileURLWithPath:)),
        previousSignatureV2: values["--previous-signature-v2"].map(URL.init(fileURLWithPath:)),
        retiredModelsManifest: retiredModelsManifest,
        mlFeaturesManifest: mlFeaturesManifest,
        allowUnchangedCandidate: allowUnchangedCandidate,
        allowEmptyV1: allowEmptyV1,
        modularCatalog: modularCatalog,
        parts: parts,
        previousCatalogV3: values["--previous-catalog-v3"].map(URL.init(fileURLWithPath:)),
        previousSignatureV3: values["--previous-signature-v3"].map(URL.init(fileURLWithPath:)),
        previousPartEvidence: values["--previous-part-evidence"].map(URL.init(fileURLWithPath:)),
        previousPointerV3: values["--previous-pointer-v3"].map(URL.init(fileURLWithPath:)),
        models: models.sorted { $0.id < $1.id },
        recipes: compatibility.recipes,
        strictReaders: compatibility.strictReaders
    )
}

private func loadCompatibility(
    _ url: URL,
    channel: CatalogChannel
) throws -> (recipes: [String: CompatibilityRecipe], strictReaders: [StrictReader]) {
    let file = try load(CompatibilityFile.self, from: url)
    guard file.schemaVersion == 1,
        Set(file.strictReaders.keys) == Set(CatalogChannel.allCases.map(\.rawValue)),
        let strictReaders = file.strictReaders[channel.rawValue]
    else {
        throw ReleaseError.invalid("The compatibility file must list strict readers for every channel")
    }
    var recipes: [String: CompatibilityRecipe] = [:]
    for recipe in file.recipes {
        guard !recipe.key.isEmpty,
            recipes[recipe.key] == nil,
            recipe.minimumDescriptorVersion >= 1,
            recipe.minimumDescriptorVersion <= recipe.maximumDescriptorVersion,
            recipe.embeddingDimension > 0,
            recipe.maximumFileBytes > 0,
            recipe.maximumFileBytes <= recipe.maximumBytes,
            partParityClasses[recipe.modelClass] != nil
        else {
            throw ReleaseError.invalid("The compatibility file contains an invalid recipe: \(recipe.key)")
        }
        recipes[recipe.key] = CompatibilityRecipe(
            key: recipe.key,
            descriptorVersions: recipe.minimumDescriptorVersion...recipe.maximumDescriptorVersion,
            embeddingDimension: recipe.embeddingDimension,
            role: recipe.role,
            capabilities: Set(recipe.capabilities),
            requiredRuntimeResources: Set(recipe.requiredRuntimeResources),
            maximumBytes: recipe.maximumBytes,
            maximumFileBytes: recipe.maximumFileBytes,
            license: recipe.license,
            modelClass: recipe.modelClass
        )
    }
    guard !recipes.isEmpty, strictReaders.allSatisfy({ !$0.recipes.isEmpty }) else {
        throw ReleaseError.invalid("The compatibility file must list recipes and each strict reader's recipes")
    }
    return (recipes, strictReaders)
}

/// Apps that reject an unknown recipe or drop retired models must keep every model they can
/// have selected. Such a catalog must wait until those apps no longer read the channel.
private func validateStrictReaders(
    _ readers: [StrictReader],
    previous: [String: CatalogModelV2],
    candidate: CatalogV2
) throws {
    let candidateByID = Dictionary(uniqueKeysWithValues: candidate.models.map { ($0.id, $0) })
    for reader in readers {
        let knownRecipes = Set(reader.recipes)
        if let model = candidate.models.first(where: { !knownRecipes.contains($0.compatibilityKey) }) {
            throw ReleaseError.invalid(
                "Apps \(reader.apps) reject the whole catalog: model \(model.id) uses unknown recipe \(model.compatibilityKey)"
            )
        }
        for (id, model) in previous.sorted(by: { $0.key < $1.key }) where model.availability ?? .active == .active {
            guard let next = candidateByID[id], next.availability ?? .active == .active else {
                throw ReleaseError.invalid("Apps \(reader.apps) lose model \(id) when a catalog retires or removes it")
            }
        }
    }
}

private func isSafeModelID(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    guard !bytes.isEmpty, bytes.count <= 128,
        isASCIILowercaseLetterOrDigit(bytes[0]),
        isASCIILowercaseLetterOrDigit(bytes[bytes.count - 1])
    else {
        return false
    }
    var previousSeparator = false
    for byte in bytes {
        guard isASCIILowercaseLetterOrDigit(byte) || byte == 0x2D else {
            return false
        }
        if byte == 0x2D {
            guard !previousSeparator else { return false }
            previousSeparator = true
        } else {
            previousSeparator = false
        }
    }
    return true
}

private func isASCIILowercaseLetterOrDigit(_ byte: UInt8) -> Bool {
    (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte)
}

private func isImmutableRevision(_ value: String) -> Bool {
    (value.count == 40 || value.count == 64)
        && value.allSatisfy { $0 >= "0" && $0 <= "9" || $0 >= "a" && $0 <= "f" }
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func sha256(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

private func fileSize(_ url: URL) throws -> Int64 {
    Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
    guard FileManager.default.fileExists(atPath: url.path) else { throw ReleaseError.missing(url) }
    return try JSONDecoder().decode(type, from: Data(contentsOf: url))
}

private func writeJSON<T: Encodable>(_ value: T, to url: URL) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(value)
    try data.write(to: url, options: .atomic)
    return data
}

private func canonicalJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

private func isContained(_ child: URL, by root: URL) -> Bool {
    let childPath = child.resolvingSymlinksInPath().standardizedFileURL.path
    let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
    return childPath == rootPath || childPath.hasPrefix(rootPath + "/")
}

private func validateCandidateDirectory(_ directory: URL, root: URL, label: String) throws -> URL {
    let standardized = directory.standardizedFileURL
    guard FileManager.default.fileExists(atPath: standardized.path) else {
        throw ReleaseError.missing(standardized)
    }
    let values = try standardized.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values.isDirectory == true,
        values.isSymbolicLink != true,
        isContained(standardized, by: root)
    else {
        throw ReleaseError.invalid("\(label) must be a regular directory inside the candidate root")
    }
    return standardized
}

private func validateCandidateFile(_ file: URL, root: URL, label: String) throws -> URL {
    let standardized = file.standardizedFileURL
    guard FileManager.default.fileExists(atPath: standardized.path) else {
        throw ReleaseError.missing(standardized)
    }
    let values = try standardized.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard values.isRegularFile == true,
        values.isSymbolicLink != true,
        isContained(standardized, by: root)
    else {
        throw ReleaseError.invalid("\(label) must be a regular file inside the candidate root")
    }
    return standardized
}

private func requireEmptyOutputDirectory(_ directory: URL) throws {
    let fileManager = FileManager.default
    guard fileManager.fileExists(atPath: directory.path) else { return }
    let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink != true else {
        throw ReleaseError.invalid("The output path must be a regular directory")
    }
    guard try fileManager.contentsOfDirectory(atPath: directory.path).isEmpty else {
        throw ReleaseError.invalid("The output directory must be empty")
    }
}

private func loadRetiredModelIDs(_ options: Options) throws -> Set<String> {
    guard let manifestURL = options.retiredModelsManifest else { return [] }
    let file = try validateCandidateFile(
        manifestURL,
        root: options.candidateRoot,
        label: "Retired models manifest"
    )
    let manifest = try load(RetiredModelsManifest.self, from: file)
    guard manifest.schemaVersion == 1,
        !manifest.modelIDs.isEmpty,
        Set(manifest.modelIDs).count == manifest.modelIDs.count,
        manifest.modelIDs.allSatisfy(isSafeModelID)
    else {
        throw ReleaseError.invalid("Retired models manifest must contain unique model IDs")
    }
    return Set(manifest.modelIDs)
}

/// The `mlFeatures` map of the candidate, or nil to keep the map of the previous catalog. An empty map ends every pause.
private func loadMLFeatures(_ options: Options) throws -> [String: MLFeatureEntry]? {
    guard let manifestURL = options.mlFeaturesManifest else { return nil }
    let file = try validateCandidateFile(manifestURL, root: options.candidateRoot, label: "ML features manifest")
    let manifest = try load(MLFeaturesManifest.self, from: file)
    guard manifest.schemaVersion == 1 else {
        throw ReleaseError.invalid("ML features manifest must use schemaVersion 1")
    }
    return manifest.mlFeatures
}

/// Apps ignore an entry that they cannot read, so the tool publishes only entries that apps read as written.
private func validateMLFeatures(_ features: [String: MLFeatureEntry]) throws {
    for (id, entry) in features.sorted(by: { $0.key < $1.key }) {
        guard id.range(of: "^[a-z][A-Za-z0-9]{0,63}$", options: .regularExpression) != nil,
            entry.state == "available" || entry.state == "paused"
        else {
            throw ReleaseError.invalid("ML feature \(id) has an invalid ID or state")
        }
        let notice = entry.notice ?? [:]
        for (language, text) in notice {
            guard language.range(of: "^[a-z]{2,3}(-[a-z0-9]{2,8})?$", options: .regularExpression) != nil,
                !text.isEmpty, text.count <= 300,
                text == text.trimmingCharacters(in: .whitespacesAndNewlines)
            else {
                throw ReleaseError.invalid("ML feature \(id) has an invalid notice")
            }
        }
        guard entry.state != "paused" || notice["en"] != nil else {
            throw ReleaseError.invalid("Paused ML feature \(id) needs an English notice")
        }
    }
}

private func regularFiles(under root: URL) throws -> [(path: String, url: URL)] {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
    var enumerationFailure: String?
    guard
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { url, error in
                enumerationFailure = "Cannot read \(url.path): \(error)"
                return false
            }
        )
    else { throw ReleaseError.invalid("Cannot enumerate \(root.path)") }

    let prefix = root.standardizedFileURL.path + "/"
    var files: [(path: String, url: URL)] = []
    for case let url as URL in enumerator {
        let values = try url.resourceValues(forKeys: keys)
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(prefix) else {
            throw ReleaseError.invalid("Candidate path escaped its model directory")
        }
        let relativePath = String(path.dropFirst(prefix.count))
        guard !relativePath.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else {
            throw ReleaseError.invalid("Hidden candidate paths are not allowed: \(relativePath)")
        }
        guard values.isSymbolicLink != true else {
            throw ReleaseError.invalid("Symbolic links are not allowed: \(relativePath)")
        }
        if values.isDirectory == true { continue }
        guard values.isRegularFile == true else {
            throw ReleaseError.invalid("Only regular files are allowed: \(relativePath)")
        }
        files.append((relativePath, url))
    }
    if let enumerationFailure {
        throw ReleaseError.invalid(enumerationFailure)
    }
    return files.sorted { $0.path < $1.path }
}

private func validateHTTPSURL(_ url: URL, label: String) throws {
    guard url.scheme == "https",
        url.host != nil,
        url.user == nil,
        url.password == nil,
        url.fragment == nil
    else {
        throw ReleaseError.invalid("\(label) must be a public HTTPS URL")
    }
}

private func isSafeCatalogRevision(_ value: String) -> Bool {
    !value.isEmpty && value.count <= 128
        && value.allSatisfy {
            ($0.isLetter || $0.isNumber) && $0.isASCII || $0 == "-" || $0 == "_"
        }
}

private func isSafeArtifactPath(_ path: String) -> Bool {
    guard !path.isEmpty,
        !path.hasPrefix("/"),
        !path.contains("\\"),
        !path.contains("\0")
    else { return false }
    return !path.split(separator: "/", omittingEmptySubsequences: false).contains {
        $0.isEmpty || $0 == "." || $0 == ".."
    }
}

private func isAllowedArtifactURL(_ url: URL, baseURL: URL, expectedPath: String) -> Bool {
    guard url.scheme?.lowercased() == "https",
        url.host?.lowercased() == baseURL.host?.lowercased(),
        url.port == baseURL.port,
        url.user == nil,
        url.password == nil,
        url.query == nil,
        url.fragment == nil
    else { return false }
    let basePath = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"
    return url.path == basePath + expectedPath
}

private func deriveV2Model(
    from legacy: CatalogModelV1,
    baseURL: URL,
    recipes: [String: CompatibilityRecipe]
) throws -> CatalogModelV2 {
    guard let compatibilityKey = legacyCompatibilityKeys[legacy.id],
        let sourceRevision = legacySourceRevisions[legacy.id],
        let recipe = recipes[compatibilityKey]
    else {
        throw ReleaseError.invalid(
            "V1-only migration cannot derive V2 metadata for \(legacy.id); provide a verified V2 catalog"
        )
    }
    guard isSafeModelID(legacy.id),
        isSafeCatalogRevision(legacy.revision),
        !legacy.artifacts.isEmpty,
        legacy.artifacts.count == Set(legacy.artifacts.map(\.path)).count
    else {
        throw ReleaseError.invalid("V1-only migration has invalid artifacts for \(legacy.id)")
    }
    if let qualification = legacy.qualification,
        qualification.artifactRevision != legacy.revision
    {
        throw ReleaseError.invalid("V1-only migration has stale qualification for \(legacy.id)")
    }

    var roots: Set<String> = []
    var paths: Set<String> = []
    var totalBytes: Int64 = 0
    for artifact in legacy.artifacts {
        guard isSafeArtifactPath(artifact.path),
            isAllowedArtifactURL(
                artifact.url,
                baseURL: baseURL,
                expectedPath: "\(legacy.id)/\(legacy.revision)/\(artifact.path)"
            ),
            artifact.sha256.count == 64,
            artifact.sha256.allSatisfy({ $0 >= "0" && $0 <= "9" || $0 >= "a" && $0 <= "f" }),
            artifact.bytes > 0,
            artifact.bytes <= recipe.maximumFileBytes
        else {
            throw ReleaseError.invalid("V1-only migration cannot safely reuse artifact metadata for \(legacy.id)")
        }
        let firstComponent = artifact.path.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
        if firstComponent.lowercased().hasSuffix(".mlmodelc")
            || firstComponent.lowercased().hasSuffix(".mlpackage")
        {
            roots.insert(firstComponent)
        }
        paths.insert(artifact.path)
        totalBytes += artifact.bytes
    }
    guard roots.count == 1,
        let modelRoot = roots.first,
        paths.contains(where: { $0.hasPrefix(modelRoot + "/") }),
        recipe.requiredRuntimeResources.isSubset(of: paths),
        paths.allSatisfy({ path in
            path == modelRoot || path.hasPrefix(modelRoot + "/")
                || recipe.requiredRuntimeResources.contains(path)
        }),
        totalBytes <= recipe.maximumBytes
    else {
        throw ReleaseError.invalid("V1-only migration cannot derive a complete download plan for \(legacy.id)")
    }

    return CatalogModelV2(
        id: legacy.id,
        availability: .active,
        compatibilityKey: compatibilityKey,
        releaseSequence: 1,
        revision: legacy.revision,
        descriptor: .init(
            identifier: legacy.id,
            version: 1,
            embeddingDimension: recipe.embeddingDimension
        ),
        sourceRevision: sourceRevision,
        licenseIdentifier: recipe.license,
        role: recipe.role,
        capabilities: recipe.capabilities.sorted(),
        artifacts: legacy.artifacts,
        qualification: legacy.qualification
    )
}

private func loadVerifiedCatalog<T: Decodable>(
    _ type: T.Type,
    catalogURL: URL,
    signatureURL: URL,
    trustedKeys: TrustedKeyList
) throws -> T {
    let data = try Data(contentsOf: catalogURL)
    let signature = try Data(contentsOf: signatureURL)
    guard trustedKeys.isValidDetachedSignature(signature, for: data) else {
        throw ReleaseError.invalid("Previous catalog signature verification failed: \(catalogURL.lastPathComponent)")
    }
    return try JSONDecoder().decode(type, from: data)
}

private typealias ArtifactRow = (path: String, source: URL, hash: String, bytes: Int64)

/// Hashes every file and holds it to the size limits of the recipe.
private func hashedRows(
    _ files: [(path: String, url: URL)], recipe: CompatibilityRecipe, label: String
) throws -> [ArtifactRow] {
    let rows = try files.map { file -> ArtifactRow in
        let bytes = try fileSize(file.url)
        guard bytes > 0, bytes <= recipe.maximumFileBytes else {
            throw ReleaseError.invalid("Artifact file size exceeds the recipe limit: \(file.path)")
        }
        return (file.path, file.url, try sha256(file.url), bytes)
    }
    let totalBytes = rows.reduce(Int64(0)) { $0 + $1.bytes }
    guard totalBytes <= recipe.maximumBytes else {
        throw ReleaseError.invalid("Artifact size exceeds the recipe limit for \(label)")
    }
    return rows
}

/// One `.mlmodelc` or `.mlpackage` root, and no file outside it except exactly the given sidecars.
private func validateRuntimeLayout(_ rows: [ArtifactRow], sidecars: Set<String>, label: String) throws {
    let roots = Set(
        rows.compactMap { row -> String? in
            let first = row.path.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
            let lowercased = first.lowercased()
            return lowercased.hasSuffix(".mlmodelc") || lowercased.hasSuffix(".mlpackage") ? first : nil
        })
    guard roots.count == 1, let modelRoot = roots.first else {
        throw ReleaseError.invalid("Exactly one .mlmodelc or .mlpackage root is required for \(label)")
    }
    let paths = Set(rows.map(\.path))
    guard paths.contains(where: { $0.hasPrefix(modelRoot + "/") }),
        sidecars.isSubset(of: paths),
        paths.allSatisfy({ path in
            path == modelRoot || path.hasPrefix(modelRoot + "/") || sidecars.contains(path)
        })
    else {
        throw ReleaseError.invalid("Runtime artifact layout failed for \(label)")
    }
}

private func validateArtifactManifest(_ manifest: ArtifactManifest, matches rows: [ArtifactRow], label: String) throws {
    guard Set(manifest.files.map(\.path)).count == manifest.files.count else {
        throw ReleaseError.invalid("Artifact manifest contains duplicate paths for \(label)")
    }
    let manifestRows = Dictionary(uniqueKeysWithValues: manifest.files.map { ($0.path, ($0.sha256, $0.bytes)) })
    guard manifestRows.count == rows.count,
        rows.allSatisfy({ manifestRows[$0.path]?.0 == $0.hash && manifestRows[$0.path]?.1 == $0.bytes })
    else {
        throw ReleaseError.invalid("Artifact manifest hash/size mismatch for \(label)")
    }
}

/// The tokenizer belongs to the text side; the image side carries no sidecar.
private func partSidecars(role: String, recipe: CompatibilityRecipe) -> Set<String> {
    role == "text" ? recipe.requiredRuntimeResources : []
}

/// A text or image part of a model: a conversion of the same source with its own files, hashes and revision.
/// The part carries measured agreement of its vectors with the full package; without it the tool refuses the part.
private func preparePart(
    input: PartInput, model manifest: ReleaseManifest, recipe: CompatibilityRecipe, options: Options
) throws -> PreparedPart {
    let label = "\(input.modelID) \(input.role) part"
    let root = try validateCandidateDirectory(input.directory, root: options.candidateRoot, label: "Part directory")
    let partManifestURL = try validateCandidateFile(
        root.appendingPathComponent("part-manifest.json"), root: options.candidateRoot, label: "Part manifest")
    let partManifest = try load(PartManifest.self, from: partManifestURL)
    // The part's source is the conversion source when the manifest names one, else the source of the release manifest.
    let expectedSource = partManifest.conversionSource.map(conversionSourceCommit) ?? manifest.sourceRevision
    guard partManifest.schemaVersion == 1,
        partManifest.modelID == input.modelID,
        partManifest.role == input.role,
        let expectedSource,
        partManifest.sourceRevision == expectedSource,
        partManifest.parity.modelClass == recipe.modelClass,
        let rule = partParityClasses[recipe.modelClass],
        partParityPasses(partManifest.parity, rule: rule)
    else {
        throw ReleaseError.invalid("Part manifest or vector parity evidence failed for \(label)")
    }
    let artifactManifest = try load(
        ArtifactManifest.self,
        from: try validateCandidateFile(
            root.appendingPathComponent("artifact-manifest.json"), root: options.candidateRoot,
            label: "Part artifact manifest"))
    guard artifactManifest.schemaVersion == 1, artifactManifest.revision == expectedSource else {
        throw ReleaseError.invalid("Artifact manifest revision mismatch for \(label)")
    }
    let files = try regularFiles(under: root).filter {
        $0.path != "artifact-manifest.json" && $0.path != "part-manifest.json"
    }
    guard !files.isEmpty else { throw ReleaseError.invalid("The \(label) has no runtime artifacts") }
    let rows = try hashedRows(files, recipe: recipe, label: label)
    try validateRuntimeLayout(rows, sidecars: partSidecars(role: input.role, recipe: recipe), label: label)
    try validateArtifactManifest(artifactManifest, matches: rows, label: label)

    let parity = partManifest.parity
    let fingerprint =
        ([
            "modelID:\(manifest.modelID)",
            "part:\(input.role)",
            "compatibilityKey:\(manifest.compatibilityKey)",
            "sourceRevision:\(partManifest.sourceRevision)",
            "conversionSource:\(partManifest.conversionSource ?? "")",
            "descriptorVersion:\(manifest.descriptorVersion)",
            "embeddingDimension:\(manifest.embeddingDimension)",
            // The measured agreement belongs to the part: other evidence is another part revision.
            "parity:\(parity.modelClass),\(parity.queryCorpusRevision),\(parity.queryCount),\(parity.languageGroups),"
                + "\(parity.minimumCosine),\(parity.top1Agreement),\(parity.meanTop10Overlap),"
                + "\(parity.worstGroupTop10Overlap)",
        ] + rows.map { "\($0.path):\($0.hash):\($0.bytes)" }).joined(separator: "\n")
    let revision =
        (input.role == "text" ? "t1-" : "i1-")
        + SHA256.hash(data: Data(fingerprint.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    let artifacts = rows.map { row in
        PreparedArtifact(
            catalog: CatalogArtifact(
                path: row.path,
                url: options.baseURL.appendingPathComponent("\(input.modelID)/\(revision)/\(row.path)"),
                sha256: row.hash,
                bytes: row.bytes
            ),
            source: row.source
        )
    }
    return PreparedPart(
        catalog: CatalogPart(role: input.role, revision: revision, artifacts: artifacts.map(\.catalog)),
        artifacts: artifacts,
        evidence: PartEvidence(
            modelID: input.modelID, role: input.role, revision: revision, sourceRevision: partManifest.sourceRevision,
            conversionSource: partManifest.conversionSource, parity: partManifest.parity)
    )
}

/// The pair ID of the release that a previous modular pointer names, after the pointer's signature and the hash of the
/// previous modular catalog have been checked.
private func previousModularRelease(pointerURL: URL, catalogURL: URL, trustedKeys: TrustedKeyList) throws -> String {
    let pointer = try JSONDecoder().decode(ActivePairPointer.self, from: Data(contentsOf: pointerURL))
    let catalogData = try Data(contentsOf: catalogURL)
    guard pointer.payload.schemaVersion == 3,
        isImmutableRevision(pointer.payload.pairID), pointer.payload.pairID.count == 64,
        let signature = Data(base64Encoded: pointer.signature),
        trustedKeys.isValidSignature(signature, algorithm: pointer.algorithm, for: try canonicalJSON(pointer.payload)),
        let object = pointer.payload.objects.first(where: { $0.name == "catalog-v3.json" }),
        object.sha256 == sha256(catalogData)
    else {
        throw ReleaseError.invalid("The previous modular pointer does not match the previous modular catalog")
    }
    return pointer.payload.pairID
}

private func prepareModel(input: ModelInput, options: Options) throws -> PreparedModel {
    let root = try validateCandidateDirectory(input.directory, root: options.candidateRoot, label: "Model directory")
    let releaseManifestURL = try validateCandidateFile(
        root.appendingPathComponent("release-manifest.json"),
        root: options.candidateRoot,
        label: "Release manifest"
    )
    let manifest = try load(ReleaseManifest.self, from: releaseManifestURL)
    guard manifest.schemaVersion == 1,
        manifest.modelID == input.id,
        let recipe = options.recipes[manifest.compatibilityKey],
        recipe.descriptorVersions.contains(manifest.descriptorVersion),
        manifest.embeddingDimension == recipe.embeddingDimension,
        manifest.role == recipe.role,
        Set(manifest.capabilities) == recipe.capabilities,
        manifest.licenseIdentifier == recipe.license,
        isImmutableRevision(manifest.sourceRevision)
    else {
        throw ReleaseError.invalid("Release manifest is outside a shipped compatibility recipe for \(input.id)")
    }
    if let expectedKey = legacyCompatibilityKeys[input.id], expectedKey != recipe.key {
        throw ReleaseError.invalid("Legacy model \(input.id) cannot change compatibility recipe")
    }

    let noticeURL = try validateCandidateFile(
        options.noticesDirectory.appendingPathComponent("\(input.id).txt"),
        root: options.candidateRoot,
        label: "Model license"
    )
    guard let notice = try? String(contentsOf: noticeURL, encoding: .utf8),
        !notice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
        throw ReleaseError.invalid("A non-empty model license file is required for \(input.id)")
    }
    let evidenceURL = try validateCandidateFile(
        options.evidenceDirectory.appendingPathComponent("\(input.id).json"),
        root: options.candidateRoot,
        label: "Release evidence"
    )
    let evidence = try load(ReleaseEvidence.self, from: evidenceURL)
    try validateHTTPSURL(evidence.sourceURL, label: "sourceURL")
    try validateHTTPSURL(evidence.licenseURL, label: "licenseURL")
    let noticeHash = try sha256(noticeURL)
    guard evidence.schemaVersion == 1,
        evidence.modelID == input.id,
        evidence.sourceRevision == manifest.sourceRevision,
        evidence.licenseIdentifier == recipe.license,
        evidence.noticeSHA256 == noticeHash,
        evidence.rights.allGranted
    else {
        throw ReleaseError.invalid("Release approval failed for \(input.id)")
    }

    let artifactManifestURL = try validateCandidateFile(
        root.appendingPathComponent("artifact-manifest.json"),
        root: options.candidateRoot,
        label: "Artifact manifest"
    )
    let artifactManifest = try load(ArtifactManifest.self, from: artifactManifestURL)
    guard artifactManifest.schemaVersion == 1,
        artifactManifest.revision == manifest.sourceRevision
    else {
        throw ReleaseError.invalid("Artifact manifest revision mismatch for \(input.id)")
    }

    let files = try regularFiles(under: root).filter {
        $0.path != "artifact-manifest.json" && $0.path != "release-manifest.json"
    }
    guard !files.isEmpty else {
        throw ReleaseError.invalid("Model \(input.id) has no runtime artifacts")
    }
    let rows = try hashedRows(files, recipe: recipe, label: input.id)
    try validateRuntimeLayout(rows, sidecars: recipe.requiredRuntimeResources, label: input.id)
    try validateArtifactManifest(artifactManifest, matches: rows, label: input.id)

    let fingerprint =
        ([
            "modelID:\(manifest.modelID)",
            "compatibilityKey:\(manifest.compatibilityKey)",
            "sourceRevision:\(manifest.sourceRevision)",
            "descriptorVersion:\(manifest.descriptorVersion)",
            "embeddingDimension:\(manifest.embeddingDimension)",
            "role:\(manifest.role)",
            "capabilities:\(manifest.capabilities.sorted().joined(separator: ","))",
            "licenseIdentifier:\(manifest.licenseIdentifier)",
        ] + rows.map { "\($0.path):\($0.hash):\($0.bytes)" }).joined(separator: "\n")
    let revision =
        "r1-"
        + SHA256.hash(data: Data(fingerprint.utf8)).prefix(8)
        .map { String(format: "%02x", $0) }.joined()
    let qualificationURL = try validateCandidateFile(
        options.qualificationDirectory.appendingPathComponent("\(input.id).json"),
        root: options.candidateRoot,
        label: "Qualification report"
    )
    let qualification = try load(Qualification.self, from: qualificationURL)
    guard qualification.schemaVersion == 1,
        qualification.modelID == input.id,
        qualification.sourceRevision == manifest.sourceRevision,
        qualification.artifactRevision == revision,
        isImmutableRevision(qualification.converterRevision),
        isImmutableRevision(qualification.qualificationCorpusRevision),
        qualification.passes(for: manifest.role),
        qualification.neuralEngineExecutionVerified,
        !qualification.reachedSeriousThermalState,
        qualification.peakResidentBytes > 0,
        qualification.imageP95Milliseconds > 0,
        !qualification.hardwareModel.isEmpty,
        !qualification.osVersion.isEmpty,
        !qualification.xcodeBuild.isEmpty,
        artifactManifest.tools["coremltools"] == qualification.coremltoolsVersion
    else {
        throw ReleaseError.invalid("Qualification gate failed or is stale for \(input.id) \(revision)")
    }

    let prefix = "\(input.id)/\(revision)/"
    let artifacts = rows.map { row in
        PreparedArtifact(
            catalog: CatalogArtifact(
                path: row.path,
                url: options.baseURL.appendingPathComponent(prefix + row.path),
                sha256: row.hash,
                bytes: row.bytes
            ),
            source: row.source
        )
    }
    let catalogQualification = CatalogQualification(validated: qualification)
    let v1 =
        legacyCompatibilityKeys[input.id] == nil
        ? nil
        : CatalogModelV1(
            id: input.id,
            revision: revision,
            artifacts: artifacts.map(\.catalog),
            qualification: catalogQualification
        )
    let v2 = CatalogModelV2(
        id: input.id,
        availability: .active,
        compatibilityKey: recipe.key,
        releaseSequence: 1,
        revision: revision,
        descriptor: .init(
            identifier: input.id,
            version: manifest.descriptorVersion,
            embeddingDimension: recipe.embeddingDimension
        ),
        sourceRevision: manifest.sourceRevision,
        licenseIdentifier: recipe.license,
        role: recipe.role,
        capabilities: recipe.capabilities.sorted(),
        artifacts: artifacts.map(\.catalog),
        qualification: catalogQualification
    )
    let parts = try options.parts.filter { $0.modelID == input.id }
        .map { try preparePart(input: $0, model: manifest, recipe: recipe, options: options) }
    return PreparedModel(
        v1: v1,
        v2: v2,
        artifacts: artifacts,
        parts: parts,
        qualification: qualification,
        evidence: evidence,
        notice: notice
    )
}

private func validatePreviousCatalogs(
    v1: CatalogV1,
    v2: CatalogV2,
    nextSequence: UInt64,
    baseURL: URL,
    recipes: [String: CompatibilityRecipe]
) throws {
    guard v1.schemaVersion == 1,
        v2.schemaVersion == 2,
        v2.catalogSequence > 0,
        v2.catalogSequence < UInt64.max,
        nextSequence == v2.catalogSequence + 1,
        v2.models.allSatisfy({ $0.releaseSequence > 0 })
    else {
        throw ReleaseError.invalid("Previous catalogs are invalid or the next sequence is not monotonic")
    }
    try validateCatalogPair(v1: v1, v2: v2, baseURL: baseURL, recipes: recipes)
}

private func validateCatalogPair(
    v1: CatalogV1,
    v2: CatalogV2,
    baseURL: URL,
    recipes: [String: CompatibilityRecipe]
) throws {
    guard v1.schemaVersion == 1,
        v2.schemaVersion == 2,
        Set(v1.models.map(\.id)).count == v1.models.count,
        Set(v2.models.map(\.id)).count == v2.models.count
    else {
        throw ReleaseError.invalid("Catalog pair contains duplicate or unsupported model IDs")
    }
    for model in v2.models {
        try validateV2Model(model, baseURL: baseURL, recipes: recipes)
    }
    let v2ByID = Dictionary(uniqueKeysWithValues: v2.models.map { ($0.id, $0) })
    for legacy in v1.models {
        guard let current = v2ByID[legacy.id] else {
            throw ReleaseError.invalid("Catalog pair is missing V2 metadata for legacy model \(legacy.id)")
        }
        guard current.availability ?? .active == .active else {
            throw ReleaseError.invalid("Catalog pair maps legacy model \(legacy.id) to a retired V2 model")
        }
        guard legacy.revision == current.revision,
            legacy.artifacts == current.artifacts,
            legacy.qualification == current.qualification
        else {
            throw ReleaseError.invalid("Catalog pair diverges for legacy model \(legacy.id)")
        }
    }
}

private func validateV2Model(
    _ model: CatalogModelV2,
    baseURL: URL,
    recipes: [String: CompatibilityRecipe]
) throws {
    guard isSafeModelID(model.id),
        let recipe = recipes[model.compatibilityKey],
        model.releaseSequence > 0,
        isSafeCatalogRevision(model.revision),
        isImmutableRevision(model.sourceRevision),
        model.licenseIdentifier == recipe.license,
        model.role == recipe.role,
        Set(model.capabilities) == recipe.capabilities,
        model.descriptor.identifier == model.id,
        recipe.descriptorVersions.contains(model.descriptor.version),
        model.descriptor.embeddingDimension == recipe.embeddingDimension,
        !model.artifacts.isEmpty,
        model.artifacts.count == Set(model.artifacts.map(\.path)).count
    else {
        throw ReleaseError.invalid("V2 model metadata is outside a shipped compatibility recipe: \(model.id)")
    }
    if let qualification = model.qualification,
        qualification.artifactRevision != model.revision
    {
        throw ReleaseError.invalid("V2 model qualification is stale: \(model.id)")
    }

    try validateArtifactSet(
        model.artifacts, id: model.id, revision: model.revision, recipe: recipe, baseURL: baseURL,
        sidecars: recipe.requiredRuntimeResources, context: "V2 model")
}

/// The artifacts of one immutable set (a model revision or a part revision): safe paths, URLs below
/// `<base>/<id>/<revision>/`, content hashes, sizes, and one model root with exactly the given sidecars.
private func validateArtifactSet(
    _ artifacts: [CatalogArtifact],
    id: String,
    revision: String,
    recipe: CompatibilityRecipe,
    baseURL: URL,
    sidecars: Set<String>,
    context: String
) throws {
    var roots: Set<String> = []
    var paths: Set<String> = []
    var totalBytes: Int64 = 0
    for artifact in artifacts {
        guard isSafeArtifactPath(artifact.path),
            isAllowedArtifactURL(
                artifact.url,
                baseURL: baseURL,
                expectedPath: "\(id)/\(revision)/\(artifact.path)"
            ),
            artifact.sha256.count == 64,
            artifact.sha256.allSatisfy({ $0 >= "0" && $0 <= "9" || $0 >= "a" && $0 <= "f" }),
            artifact.bytes > 0,
            artifact.bytes <= recipe.maximumFileBytes
        else {
            throw ReleaseError.invalid("\(context) artifact metadata is invalid: \(id)")
        }
        let firstComponent = artifact.path.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
        if firstComponent.lowercased().hasSuffix(".mlmodelc")
            || firstComponent.lowercased().hasSuffix(".mlpackage")
        {
            roots.insert(firstComponent)
        }
        paths.insert(artifact.path)
        totalBytes += artifact.bytes
    }
    guard roots.count == 1,
        let modelRoot = roots.first,
        paths.contains(where: { $0.hasPrefix(modelRoot + "/") }),
        sidecars.isSubset(of: paths),
        paths.allSatisfy({ path in
            path == modelRoot || path.hasPrefix(modelRoot + "/") || sidecars.contains(path)
        }),
        totalBytes <= recipe.maximumBytes
    else {
        throw ReleaseError.invalid("\(context) artifact layout is invalid: \(id)")
    }
}

/// Every part of the modular catalog. The `full` part and the model fields come from catalog-v2 by construction; the
/// other parts come from this run or from the previous modular catalog, so each of them is checked again: a text or
/// image part of the model revision, with its own immutable files below the models directory.
private func validateModularCatalog(
    _ modular: CatalogV3,
    baseURL: URL,
    recipes: [String: CompatibilityRecipe]
) throws {
    for model in modular.models {
        let extraParts = model.parts.filter { $0.role != "full" }
        guard let recipe = recipes[model.compatibilityKey] else {
            throw ReleaseError.invalid("The modular catalog names an unknown recipe for \(model.id)")
        }
        guard Set(extraParts.map(\.role)).count == extraParts.count,
            extraParts.allSatisfy({ partRoles.contains($0.role) })
        else {
            throw ReleaseError.invalid("Modular part roles are invalid or repeat: \(model.id)")
        }
        // A revision names the content of one part: no two parts of a model have the same one.
        guard Set(extraParts.map(\.revision)).count == extraParts.count else {
            throw ReleaseError.invalid("Modular part revisions repeat: \(model.id)")
        }
        for part in extraParts {
            // The reader refuses a part whose capability the recipe lacks, so the tool never writes one.
            guard recipe.capabilities.contains(part.role == "text" ? "textEmbedding" : "imageEmbedding") else {
                throw ReleaseError.invalid(
                    "Modular \(part.role) part needs a capability that the recipe lacks: \(model.id)")
            }
            guard isSafeCatalogRevision(part.revision), part.revision != model.revision else {
                throw ReleaseError.invalid("Modular part revision is invalid: \(model.id) \(part.role)")
            }
            try validateArtifactSet(
                part.artifacts, id: model.id, revision: part.revision, recipe: recipe, baseURL: baseURL,
                sidecars: partSidecars(role: part.role, recipe: recipe), context: "Modular \(part.role) part")
        }
    }
}

private func hasSameReleaseContent(_ lhs: CatalogModelV2, _ rhs: CatalogModelV2) -> Bool {
    lhs.id == rhs.id
        && lhs.compatibilityKey == rhs.compatibilityKey
        && lhs.revision == rhs.revision
        && lhs.descriptor == rhs.descriptor
        && lhs.sourceRevision == rhs.sourceRevision
        && lhs.licenseIdentifier == rhs.licenseIdentifier
        && lhs.role == rhs.role
        && lhs.capabilities == rhs.capabilities
        && lhs.artifacts == rhs.artifacts
        && lhs.qualification == rhs.qualification
}

private func nextModelReleaseSequence(
    candidate: CatalogModelV2,
    previous: CatalogModelV2?,
    allowUnchanged: Bool
) throws -> UInt64 {
    guard let previous else {
        guard candidate.descriptor.version == 1 else {
            throw ReleaseError.invalid("A new model must start at descriptor version 1: \(candidate.id)")
        }
        return 1
    }
    guard previous.releaseSequence < UInt64.max else {
        throw ReleaseError.invalid("Model release sequence overflow for \(candidate.id)")
    }
    guard candidate.compatibilityKey == previous.compatibilityKey else {
        throw ReleaseError.invalid("An existing model cannot change compatibility recipe: \(candidate.id)")
    }
    if hasSameReleaseContent(candidate, previous) {
        if previous.availability ?? .active == .retired,
            candidate.availability ?? .active == .active
        {
            return previous.releaseSequence + 1
        }
        guard allowUnchanged else {
            throw ReleaseError.invalid("The candidate does not change model \(candidate.id)")
        }
        return previous.releaseSequence + 1
    }

    let artifactChanged =
        candidate.revision != previous.revision
        || candidate.artifacts != previous.artifacts
        || candidate.sourceRevision != previous.sourceRevision
    if artifactChanged {
        guard previous.descriptor.version < 65_535,
            candidate.descriptor.version == previous.descriptor.version + 1
        else {
            throw ReleaseError.invalid(
                "A model artifact update must increment descriptorVersion by one: \(candidate.id)"
            )
        }
    } else if candidate.descriptor != previous.descriptor {
        throw ReleaseError.invalid(
            "Descriptor metadata cannot change without a new model artifact revision: \(candidate.id)"
        )
    }
    return previous.releaseSequence + 1
}

private func fileDigest(_ url: URL, path: String) throws -> ReleasePairManifest.File {
    ReleasePairManifest.File(path: path, sha256: try sha256(url), bytes: try fileSize(url))
}

private func uploadScript(
    options: Options,
    prepared: [PreparedModel],
    historyFiles: [(url: URL, path: String)],
    metadataFiles: [(url: URL, path: String)],
    pairID: String,
    catalogV2URL: URL,
    signatureV2URL: URL,
    pairManifestURL: URL,
    pointerURL: URL,
    modularPointerURL: URL?,
    carriedParts: [(modelID: String, part: CatalogPart)],
    carriedEvidence: [PartEvidenceBundle.Carried]
) throws -> String {
    // The signer body is shared with scripts/rollback-ml-model-release.sh; the generated script embeds it.
    let r2RequestBody = try String(
        contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("r2_request.py"),
        encoding: .utf8)
    let r2RequestFunction = """
        r2_request() {
          local method=$1 key=$2 file=${3:-} immutable=${4:-0} maximum_bytes=${5:-0}
          python3 - "$method" "$bucket" "$key" "$file" "$immutable" "$maximum_bytes" <<'PY'
        \(r2RequestBody)PY
        }
        """
    var lines = [
        "#!/bin/zsh",
        "set -euo pipefail",
        "command -v python3 >/dev/null || { echo 'python3 is required for signed R2 requests' >&2; exit 1; }",
        ": \"${R2_ENDPOINT:?R2_ENDPOINT is required}\"",
        ": \"${R2_ACCESS_KEY_ID:?R2_ACCESS_KEY_ID is required}\"",
        ": \"${R2_SECRET_ACCESS_KEY:?R2_SECRET_ACCESS_KEY is required}\"",
        "release_tmp=$(mktemp -d)",
        "trap 'rm -rf \"$release_tmp\"' EXIT",
        "bucket=\(shellQuote(options.bucket))",
        r2RequestFunction,
        "upload_immutable() {",
        "  local source=$1 key=$2 expected_hash=$3 expected_bytes=$4 verify actual_hash actual_bytes",
        "  verify=\"$release_tmp/verify-${expected_hash}-${RANDOM}\"",
        "  if r2_request PUT \"$key\" \"$source\" 1; then",
        "    :",
        "  elif [[ $? == 42 ]]; then",
        "    echo \"Conditional PutObject found existing $key; verifying its bytes\" >&2",
        "    r2_request GET \"$key\" \"$verify\" 0 \"$expected_bytes\" || { echo \"Immutable object is unavailable: $key\" >&2; exit 1; }",
        "  else",
        "    echo \"Conditional PutObject failed for $key\" >&2",
        "    exit 1",
        "  fi",
        "  if [[ ! -f \"$verify\" ]]; then",
        "    r2_request GET \"$key\" \"$verify\" 0 \"$expected_bytes\"",
        "  fi",
        "  actual_hash=$(shasum -a 256 \"$verify\" | awk '{print $1}')",
        "  actual_bytes=$(stat -f %z \"$verify\")",
        "  [[ \"$actual_hash\" == \"$expected_hash\" && \"$actual_bytes\" == \"$expected_bytes\" ]] || { echo \"Immutable object mismatch: $key\" >&2; exit 1; }",
        "}",
        "publish_catalog_mirror() {",
        "  local name=$1 source=$2 expected_hash=$3 expected_bytes=$4 verify actual_hash actual_bytes",
        "  verify=\"$release_tmp/mirror-$name\"",
        "  r2_request PUT \"$name\" \"$source\" 0",
        "  r2_request GET \"$name\" \"$verify\" 0 \"$expected_bytes\"",
        "  actual_hash=$(shasum -a 256 \"$verify\" | awk '{print $1}')",
        "  actual_bytes=$(stat -f %z \"$verify\")",
        "  [[ \"$actual_hash\" == \"$expected_hash\" && \"$actual_bytes\" == \"$expected_bytes\" ]] || { echo \"Catalog mirror mismatch: $name\" >&2; exit 1; }",
        "}",
        "publish_pointer() {",
        "  local source=$1",
        "  r2_request PUT active-pair.json \"$source\" 0",
        "}",
        "",
    ]
    if modularPointerURL != nil {
        lines += [
            "verify_carried_object() {",
            "  local key=$1 expected_hash=$2 expected_bytes=$3 verify actual_hash actual_bytes",
            "  verify=\"$release_tmp/carried-${expected_hash}-${RANDOM}\"",
            "  r2_request GET \"$key\" \"$verify\" 0 \"$expected_bytes\" || { echo \"Carried part object is unavailable: $key\" >&2; exit 1; }",
            "  actual_hash=$(shasum -a 256 \"$verify\" | awk '{print $1}')",
            "  actual_bytes=$(stat -f %z \"$verify\")",
            "  [[ \"$actual_hash\" == \"$expected_hash\" && \"$actual_bytes\" == \"$expected_bytes\" ]] || { echo \"Carried part object mismatch: $key\" >&2; exit 1; }",
            "}",
            "publish_modular_pointer() {",
            "  local source=$1",
            "  r2_request PUT active-v3.json \"$source\" 0",
            "}",
            "",
        ]
    }

    for model in prepared {
        for artifact in model.artifacts {
            let key = "models/\(model.v2.id)/\(model.v2.revision)/\(artifact.catalog.path)"
            lines.append(
                "upload_immutable \(shellQuote(artifact.source.path)) \(shellQuote(key)) "
                    + "\(shellQuote(artifact.catalog.sha256)) \(artifact.catalog.bytes)"
            )
        }
    }
    // The files of a part are as immutable as a model: a part revision names its content.
    for model in prepared {
        for part in model.parts {
            for artifact in part.artifacts {
                let key = "models/\(model.v2.id)/\(part.catalog.revision)/\(artifact.catalog.path)"
                lines.append(
                    "upload_immutable \(shellQuote(artifact.source.path)) \(shellQuote(key)) "
                        + "\(shellQuote(artifact.catalog.sha256)) \(artifact.catalog.bytes)"
                )
            }
        }
    }
    for file in historyFiles {
        let digest = try fileDigest(file.url, path: file.path)
        lines.append(
            "upload_immutable \(shellQuote(file.url.path)) "
                + "\(shellQuote("catalog-history/\(pairID)/\(file.path)")) "
                + "\(shellQuote(digest.sha256)) \(digest.bytes)"
        )
    }
    for file in metadataFiles {
        let digest = try fileDigest(file.url, path: file.path)
        lines.append(
            "upload_immutable \(shellQuote(file.url.path)) "
                + "\(shellQuote("model-releases/\(pairID)/\(file.path)")) "
                + "\(shellQuote(digest.sha256)) \(digest.bytes)"
        )
    }

    // A carried part was uploaded by an earlier release: it must still be in the bucket before any mutable write.
    for carried in carriedParts {
        for artifact in carried.part.artifacts {
            let key = "models/\(carried.modelID)/\(carried.part.revision)/\(artifact.path)"
            lines.append(
                "verify_carried_object \(shellQuote(key)) \(shellQuote(artifact.sha256)) \(artifact.bytes)")
        }
    }

    // The evidence files that carried parts point to must still be in the bucket, too.
    var checkedEvidence: Set<String> = []
    for evidence in carriedEvidence {
        let key = "model-releases/\(evidence.evidenceRelease)/part-evidence-v1.json"
        guard checkedEvidence.insert(key).inserted else { continue }
        lines.append(
            "verify_carried_object \(shellQuote(key)) \(shellQuote(evidence.evidenceSHA256)) \(evidence.evidenceBytes)")
    }

    // The root catalog-v1.json and catalog-v1.sig stay the published legacy pair: shipped apps verify them with the
    // legacy key, which signs nothing new. They read the V1 copy of a pair only after the pointer verifies.
    for (url, name) in [
        (signatureV2URL, "catalog-v2.sig"),
        (catalogV2URL, "catalog-v2.json"),
    ] {
        let digest = try fileDigest(url, path: name)
        lines.append(
            "publish_catalog_mirror \(shellQuote(name)) \(shellQuote(url.path)) "
                + "\(shellQuote(digest.sha256)) \(digest.bytes)"
        )
    }

    lines.append("publish_pointer \(shellQuote(pointerURL.path))")
    // The modular pointer goes last: it names only objects that exist, and the current pointer is already active.
    if let modularPointerURL {
        lines.append("publish_modular_pointer \(shellQuote(modularPointerURL.path))")
    }
    lines.append(
        "echo \(shellQuote("Published immutable catalog pair \(pairID); active-pair.json\(modularPointerURL == nil ? " is" : " and active-v3.json are") the only mutable activation object\(modularPointerURL == nil ? "" : "s")"))"
    )
    return lines.joined(separator: "\n") + "\n"
}

do {
    let options = try parseOptions()
    let fileManager = FileManager.default
    try requireEmptyOutputDirectory(options.output)
    _ = try validateCandidateDirectory(options.candidateRoot, root: options.candidateRoot, label: "Candidate root")
    _ = try validateCandidateDirectory(
        options.evidenceDirectory, root: options.candidateRoot, label: "Evidence directory")
    _ = try validateCandidateDirectory(
        options.qualificationDirectory, root: options.candidateRoot, label: "Qualification directory")
    _ = try validateCandidateDirectory(
        options.noticesDirectory, root: options.candidateRoot, label: "Notices directory")

    let signer = try CatalogSigner(seed: options.signingSeed, trustedKeys: options.trustedKeys)

    var previousV1: CatalogV1?
    var previousV2: CatalogV2?
    let retiredModelIDs = try loadRetiredModelIDs(options)
    let candidateModelIDs = Set(options.models.map(\.id))
    guard candidateModelIDs.isDisjoint(with: retiredModelIDs) else {
        throw ReleaseError.invalid("A model cannot be updated and retired in the same release")
    }
    if let catalogV1URL = options.previousCatalogV1,
        let signatureV1URL = options.previousSignatureV1
    {
        previousV1 = try loadVerifiedCatalog(
            CatalogV1.self,
            catalogURL: catalogV1URL,
            signatureURL: signatureV1URL,
            trustedKeys: options.trustedKeys
        )
    }
    if let catalogV2URL = options.previousCatalogV2,
        let signatureV2URL = options.previousSignatureV2
    {
        previousV2 = try loadVerifiedCatalog(
            CatalogV2.self,
            catalogURL: catalogV2URL,
            signatureURL: signatureV2URL,
            trustedKeys: options.trustedKeys
        )
    }
    if let previousV1, let previousV2 {
        try validatePreviousCatalogs(
            v1: previousV1,
            v2: previousV2,
            nextSequence: options.catalogSequence,
            baseURL: options.baseURL,
            recipes: options.recipes
        )
    } else if let previousV1 {
        guard options.catalogSequence == 1 else {
            throw ReleaseError.invalid("A V1-only migration must create catalog sequence 1")
        }
        guard previousV1.schemaVersion == 1 else {
            throw ReleaseError.invalid("The verified previous catalog-v1 has an unsupported schema")
        }
        guard Set(previousV1.models.map(\.id)).count == previousV1.models.count else {
            throw ReleaseError.invalid("The verified previous catalog-v1 contains duplicate model IDs")
        }
    } else if options.catalogSequence != 1 {
        throw ReleaseError.invalid("The initial catalog sequence must be 1")
    }

    let prepared = try options.models.map { try prepareModel(input: $0, options: options) }
    var v1ByID = Dictionary(uniqueKeysWithValues: (previousV1?.models ?? []).map { ($0.id, $0) })
    var v2ByID = Dictionary(uniqueKeysWithValues: (previousV2?.models ?? []).map { ($0.id, $0) })
    if previousV2 == nil, let previousV1 {
        for legacy in previousV1.models {
            let derived = try deriveV2Model(from: legacy, baseURL: options.baseURL, recipes: options.recipes)
            v2ByID[derived.id] = derived
        }
    }
    let previousModels = v2ByID
    for model in prepared {
        if let v1 = model.v1 { v1ByID[v1.id] = v1 }
        let releaseSequence = try nextModelReleaseSequence(
            candidate: model.v2,
            previous: v2ByID[model.v2.id],
            allowUnchanged: options.allowUnchangedCandidate
        )
        v2ByID[model.v2.id] = CatalogModelV2(
            id: model.v2.id,
            availability: .active,
            compatibilityKey: model.v2.compatibilityKey,
            releaseSequence: releaseSequence,
            revision: model.v2.revision,
            descriptor: model.v2.descriptor,
            sourceRevision: model.v2.sourceRevision,
            licenseIdentifier: model.v2.licenseIdentifier,
            role: model.v2.role,
            capabilities: model.v2.capabilities,
            artifacts: model.v2.artifacts,
            qualification: model.v2.qualification
        )
    }
    for id in retiredModelIDs.sorted() {
        guard let previous = v2ByID[id] else {
            throw ReleaseError.invalid("Unknown retirement ID: \(id)")
        }
        guard previous.availability ?? .active == .active else {
            throw ReleaseError.invalid("Model is already retired: \(id)")
        }
        guard previous.releaseSequence < UInt64.max else {
            throw ReleaseError.invalid("Model release sequence overflow for \(id)")
        }
        v2ByID[id] = CatalogModelV2(
            id: previous.id,
            availability: .retired,
            compatibilityKey: previous.compatibilityKey,
            releaseSequence: previous.releaseSequence + 1,
            revision: previous.revision,
            descriptor: previous.descriptor,
            sourceRevision: previous.sourceRevision,
            licenseIdentifier: previous.licenseIdentifier,
            role: previous.role,
            capabilities: previous.capabilities,
            artifacts: previous.artifacts,
            qualification: previous.qualification
        )
        v1ByID.removeValue(forKey: id)
    }
    guard !v1ByID.isEmpty || options.allowEmptyV1 else {
        if retiredModelIDs.isEmpty {
            throw ReleaseError.invalid("The initial release must include a legacy catalog-v1 model")
        }
        throw ReleaseError.invalid("Retirement would remove the final V1 model")
    }
    // Apps read the V1 or the V2 catalog of a pair, so both carry the same map.
    let mlFeatures = try loadMLFeatures(options) ?? previousV2?.mlFeatures ?? previousV1?.mlFeatures ?? [:]
    try validateMLFeatures(mlFeatures)
    let catalogV1 = CatalogV1(
        models: v1ByID.values.sorted { $0.id < $1.id },
        mlFeatures: mlFeatures.isEmpty ? nil : mlFeatures
    )
    let catalogV2 = CatalogV2(
        catalogSequence: options.catalogSequence,
        models: v2ByID.values.sorted { $0.id < $1.id },
        mlFeatures: mlFeatures.isEmpty ? nil : mlFeatures
    )
    try validateStrictReaders(options.strictReaders, previous: previousModels, candidate: catalogV2)
    try validateCatalogPair(v1: catalogV1, v2: catalogV2, baseURL: options.baseURL, recipes: options.recipes)
    try fileManager.createDirectory(at: options.output, withIntermediateDirectories: true)
    let catalogV1URL = options.output.appendingPathComponent("catalog-v1.json")
    let catalogV1Data = try writeJSON(catalogV1, to: catalogV1URL)
    let signatureV1URL = options.output.appendingPathComponent("catalog-v1.sig")
    try signer.detachedSignature(for: catalogV1Data).write(to: signatureV1URL, options: .atomic)

    let catalogV2URL = options.output.appendingPathComponent("catalog-v2.json")
    let catalogV2Data = try writeJSON(catalogV2, to: catalogV2URL)
    let signatureV2URL = options.output.appendingPathComponent("catalog-v2.sig")
    try signer.detachedSignature(for: catalogV2Data).write(to: signatureV2URL, options: .atomic)

    guard try JSONDecoder().decode(CatalogV1.self, from: catalogV1Data) == catalogV1,
        try JSONDecoder().decode(CatalogV2.self, from: catalogV2Data) == catalogV2,
        options.trustedKeys.isValidDetachedSignature(try Data(contentsOf: signatureV1URL), for: catalogV1Data),
        options.trustedKeys.isValidDetachedSignature(try Data(contentsOf: signatureV2URL), for: catalogV2Data)
    else {
        throw ReleaseError.invalid("Generated catalogs failed round-trip verification")
    }

    let pairFiles = [
        try fileDigest(catalogV1URL, path: "catalog-v1.json"),
        try fileDigest(signatureV1URL, path: "catalog-v1.sig"),
        try fileDigest(catalogV2URL, path: "catalog-v2.json"),
        try fileDigest(signatureV2URL, path: "catalog-v2.sig"),
    ].sorted { $0.path < $1.path }
    let pairManifest = ReleasePairManifest(
        catalogSequence: options.catalogSequence,
        repositoryRevision: options.repositoryRevision,
        releasedAt: options.releasedAt,
        files: pairFiles,
        models: catalogV2.models.map {
            .init(id: $0.id, revision: $0.revision, availability: $0.availability)
        }
    )
    let pairManifestURL = options.output.appendingPathComponent("release-pair.json")
    let pairManifestData = try writeJSON(pairManifest, to: pairManifestURL)
    let pairID = sha256(pairManifestData)
    try (pairID + "\n").write(
        to: options.output.appendingPathComponent("release-pair.sha256"),
        atomically: true,
        encoding: .utf8
    )

    let pointerObjects =
        pairFiles.map { file in
            ActivePairObject(
                name: file.path,
                path: "catalog-history/\(pairID)/\(file.path)",
                sha256: file.sha256,
                bytes: file.bytes
            )
        } + [
            ActivePairObject(
                name: "release-pair.json",
                path: "catalog-history/\(pairID)/release-pair.json",
                sha256: pairID,
                bytes: try fileSize(pairManifestURL)
            )
        ]
    let pointerPayload = ActivePairPayload(
        pairID: pairID,
        catalogSequence: options.catalogSequence,
        objects: pointerObjects
    )
    let pointerPayloadData = try canonicalJSON(pointerPayload)
    let pointerSignature = try signer.signature(for: pointerPayloadData).base64EncodedString()
    let pointerURL = options.output.appendingPathComponent("active-pair.json")
    let pointerData = try writeJSON(
        ActivePairPointer(payload: pointerPayload, signature: pointerSignature, algorithm: CatalogSigner.algorithm),
        to: pointerURL
    )
    guard let pointerSignatureData = Data(base64Encoded: pointerSignature),
        options.trustedKeys.isValidSignature(
            pointerSignatureData, algorithm: CatalogSigner.algorithm, for: pointerPayloadData),
        try JSONDecoder().decode(ActivePairPointer.self, from: pointerData).payload == pointerPayload
    else {
        throw ReleaseError.invalid("Generated active catalog pointer failed verification")
    }

    var modularFiles: [(url: URL, path: String)] = []
    var modularPointerURL: URL?
    var modularMetadataFiles: [(url: URL, path: String)] = []
    var modularPartsByModel: [String: [CatalogPart]] = [:]
    var modularCarriedParts: [(modelID: String, part: CatalogPart)] = []
    var modularCarriedEvidence: [PartEvidenceBundle.Carried] = []
    if options.modularCatalog {
        var previousV3: CatalogV3?
        var previousRelease: String?
        if let catalogURL = options.previousCatalogV3, let signatureURL = options.previousSignatureV3,
            let pointerURL = options.previousPointerV3
        {
            let loaded = try loadVerifiedCatalog(
                CatalogV3.self, catalogURL: catalogURL, signatureURL: signatureURL, trustedKeys: options.trustedKeys)
            guard loaded.schemaVersion == 3, loaded.catalogSequence == previousV2?.catalogSequence else {
                throw ReleaseError.invalid("The previous modular catalog is not the one of the previous release")
            }
            guard Set(loaded.models.map(\.id)).count == loaded.models.count else {
                throw ReleaseError.invalid("The previous modular catalog contains duplicate model IDs")
            }
            previousV3 = loaded
            previousRelease = try previousModularRelease(
                pointerURL: pointerURL, catalogURL: catalogURL, trustedKeys: options.trustedKeys)
        }
        let previousByID = Dictionary(uniqueKeysWithValues: (previousV3?.models ?? []).map { ($0.id, $0) })
        let suppliedByID = Dictionary(uniqueKeysWithValues: prepared.map { ($0.v2.id, $0.parts.map(\.catalog)) })
        var carriedParts: [(modelID: String, part: CatalogPart)] = []
        let modularModels = catalogV2.models.map { model -> CatalogModelV3 in
            let supplied = suppliedByID[model.id] ?? []
            // A part is a conversion of one model revision: a model that changed in this run drops its older parts.
            let carried = (previousByID[model.id].flatMap { $0.revision == model.revision ? $0.parts : nil } ?? [])
                .filter { part in part.role != "full" && !supplied.contains { $0.role == part.role } }
            carriedParts += carried.map { (model.id, $0) }
            return CatalogModelV3(model, extraParts: supplied + carried)
        }
        let catalogV3 = CatalogV3(
            catalogSequence: options.catalogSequence,
            models: modularModels,
            mlFeatures: mlFeatures.isEmpty ? nil : mlFeatures
        )
        try validateModularCatalog(catalogV3, baseURL: options.baseURL, recipes: options.recipes)
        // The evidence of a carried part comes from the evidence file of the previous release. It is tied to the
        // previous pointer, and a refusal comes before any modular file is signed or written.
        var previousEvidence: PartEvidenceBundle?
        var previousEvidenceDigest: (sha256: String, bytes: Int64)?
        if let url = options.previousPartEvidence {
            let data = try Data(contentsOf: url)
            let loaded = try JSONDecoder().decode(PartEvidenceBundle.self, from: data)
            guard loaded.schemaVersion == 1 else {
                throw ReleaseError.invalid("The previous part evidence has an unsupported schema")
            }
            guard loaded.release == previousRelease else {
                throw ReleaseError.invalid("The previous part evidence belongs to another release")
            }
            previousEvidence = loaded
            previousEvidenceDigest = (sha256(data), Int64(data.count))
        }
        let carriedEvidence = try carriedParts.map { carried -> PartEvidenceBundle.Carried in
            let key = (carried.modelID, carried.part.role, carried.part.revision)
            let fromPrevious = previousEvidence?.parts.contains { ($0.modelID, $0.role, $0.revision) == key } ?? false
            let release: (id: String, sha256: String, bytes: Int64)? =
                fromPrevious
                ? previousEvidence.flatMap { bundle in
                    previousEvidenceDigest.map { (bundle.release, $0.sha256, $0.bytes) }
                }
                : previousEvidence?.carried.first { ($0.modelID, $0.role, $0.revision) == key }
                    .map { ($0.evidenceRelease, $0.evidenceSHA256, $0.evidenceBytes) }
            guard let release, !release.id.isEmpty, !release.sha256.isEmpty else {
                throw ReleaseError.invalid(
                    "A carried part has no recorded evidence: \(carried.modelID) \(carried.part.role)")
            }
            return .init(
                modelID: carried.modelID, role: carried.part.role, revision: carried.part.revision,
                evidenceRelease: release.id, evidenceSHA256: release.sha256, evidenceBytes: release.bytes)
        }
        let catalogV3URL = options.output.appendingPathComponent("catalog-v3.json")
        let catalogV3Data = try writeJSON(catalogV3, to: catalogV3URL)
        let signatureV3URL = options.output.appendingPathComponent("catalog-v3.sig")
        try signer.detachedSignature(for: catalogV3Data).write(to: signatureV3URL, options: .atomic)
        guard try JSONDecoder().decode(CatalogV3.self, from: catalogV3Data) == catalogV3,
            options.trustedKeys.isValidDetachedSignature(try Data(contentsOf: signatureV3URL), for: catalogV3Data)
        else {
            throw ReleaseError.invalid("The generated modular catalog failed round-trip verification")
        }
        // The pointer names the current pair it was generated with, so that the two documents cannot drift apart.
        let modularObjects = [
            try fileDigest(catalogV3URL, path: "catalog-v3.json"),
            try fileDigest(signatureV3URL, path: "catalog-v3.sig"),
        ].map { file in
            ActivePairObject(
                name: file.path, path: "catalog-history/\(pairID)/\(file.path)", sha256: file.sha256, bytes: file.bytes)
        }
        let modularPayload = ActivePairPayload(
            schemaVersion: 3, pairID: pairID, catalogSequence: options.catalogSequence, objects: modularObjects)
        let modularPayloadData = try canonicalJSON(modularPayload)
        let modularSignature = try signer.signature(for: modularPayloadData).base64EncodedString()
        let modularPointerFile = options.output.appendingPathComponent("active-v3.json")
        let modularPointerData = try writeJSON(
            ActivePairPointer(payload: modularPayload, signature: modularSignature, algorithm: CatalogSigner.algorithm),
            to: modularPointerFile
        )
        guard let modularSignatureData = Data(base64Encoded: modularSignature),
            options.trustedKeys.isValidSignature(
                modularSignatureData, algorithm: CatalogSigner.algorithm, for: modularPayloadData),
            try JSONDecoder().decode(ActivePairPointer.self, from: modularPointerData).payload == modularPayload
        else {
            throw ReleaseError.invalid("Generated modular catalog pointer failed verification")
        }
        modularFiles = [(catalogV3URL, "catalog-v3.json"), (signatureV3URL, "catalog-v3.sig")]
        modularPointerURL = modularPointerFile
        let partEvidenceURL = options.output.appendingPathComponent("part-evidence-v1.json")
        _ = try writeJSON(
            PartEvidenceBundle(
                schemaVersion: 1, release: pairID, previousRelease: previousRelease,
                parts: prepared.flatMap(\.parts).map(\.evidence).sorted {
                    ($0.modelID, $0.role) < ($1.modelID, $1.role)
                },
                carried: carriedEvidence.sorted { ($0.modelID, $0.role) < ($1.modelID, $1.role) }),
            to: partEvidenceURL)
        modularMetadataFiles = [(partEvidenceURL, "part-evidence-v1.json")]
        modularPartsByModel = Dictionary(
            uniqueKeysWithValues: modularModels.map { ($0.id, $0.parts.filter { $0.role != "full" }) })
        modularCarriedParts = carriedParts
        modularCarriedEvidence = carriedEvidence
    }

    let provenance = ReleaseProvenance(
        repositoryRevision: options.repositoryRevision,
        releasedAt: options.releasedAt,
        catalogSequence: options.catalogSequence,
        models: catalogV2.models.map {
            ReleaseProvenance.Entry(
                id: $0.id,
                availability: $0.availability,
                compatibilityKey: $0.compatibilityKey,
                sourceRevision: $0.sourceRevision,
                artifactRevision: $0.revision,
                artifacts: $0.artifacts,
                qualification: $0.qualification,
                parts: modularPartsByModel[$0.id]
            )
        }
    )
    let provenanceURL = options.output.appendingPathComponent("provenance-v1.json")
    _ = try writeJSON(provenance, to: provenanceURL)

    let evidenceBundle = ReleaseEvidenceBundle(models: prepared.map(\.evidence).sorted { $0.modelID < $1.modelID })
    let evidenceURL = options.output.appendingPathComponent("release-evidence-v1.json")
    _ = try writeJSON(evidenceBundle, to: evidenceURL)

    let noticesURL = options.output.appendingPathComponent("MODEL-LICENSES.txt")
    let notices =
        prepared
        .sorted { $0.v2.id < $1.v2.id }
        .map { "=== \($0.v2.id) \($0.v2.revision) ===\n\($0.notice.trimmingCharacters(in: .whitespacesAndNewlines))" }
        .joined(separator: "\n\n") + "\n"
    try notices.write(to: noticesURL, atomically: true, encoding: .utf8)

    let catalogRootURL = options.baseURL.deletingLastPathComponent()
    let sbom = SPDXDocument(
        name: "Encrypted Memories ML \(pairID.prefix(16))",
        documentNamespace:
            catalogRootURL
            .appendingPathComponent("model-releases/\(pairID)/sbom.spdx.json")
            .absoluteString,
        creationInfo: [
            "created": AnyEncodable(options.releasedAt),
            "creators": AnyEncodable(["Tool: Encrypted Memories prepare-ml-model-release.swift"]),
        ],
        packages: catalogV2.models.map { model in
            SPDXDocument.Package(
                spdxID: "SPDXRef-\(model.id)",
                name: model.id,
                versionInfo: model.revision,
                downloadLocation: options.baseURL
                    .appendingPathComponent("\(model.id)/\(model.revision)/")
                    .absoluteString,
                licenseConcluded: model.licenseIdentifier,
                licenseDeclared: model.licenseIdentifier
            )
        }
    )
    let sbomURL = options.output.appendingPathComponent("sbom.spdx.json")
    _ = try writeJSON(sbom, to: sbomURL)

    let historyFiles =
        [
            (catalogV1URL, "catalog-v1.json"),
            (signatureV1URL, "catalog-v1.sig"),
            (catalogV2URL, "catalog-v2.json"),
            (signatureV2URL, "catalog-v2.sig"),
            (pairManifestURL, "release-pair.json"),
        ] + modularFiles
    let metadataFiles =
        [
            (provenanceURL, "provenance-v1.json"),
            (evidenceURL, "release-evidence-v1.json"),
            (noticesURL, "MODEL-LICENSES.txt"),
            (sbomURL, "sbom.spdx.json"),
            (pairManifestURL, "release-pair.json"),
        ] + modularMetadataFiles
    let publishURL = options.output.appendingPathComponent("publish-r2.sh")
    let script = try uploadScript(
        options: options,
        prepared: prepared,
        historyFiles: historyFiles,
        metadataFiles: metadataFiles,
        pairID: pairID,
        catalogV2URL: catalogV2URL,
        signatureV2URL: signatureV2URL,
        pairManifestURL: pairManifestURL,
        pointerURL: pointerURL,
        modularPointerURL: modularPointerURL,
        carriedParts: modularCarriedParts,
        carriedEvidence: modularCarriedEvidence
    )
    try script.write(to: publishURL, atomically: true, encoding: .utf8)
    try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: publishURL.path)

    print("Prepared \(prepared.count) compatible model update(s)")
    if !retiredModelIDs.isEmpty {
        print("Retired \(retiredModelIDs.count) model(s)")
    }
    print("Catalog sequence: \(options.catalogSequence)")
    print("Catalog pair: \(pairID)")
    if options.modularCatalog { print("Modular catalog: catalog-v3.json with active-v3.json") }
    print("Publication script: \(publishURL.path)")
    print("No remote state was changed")
} catch {
    fputs("error: \(error)\n", stderr)
    exit(1)
}
