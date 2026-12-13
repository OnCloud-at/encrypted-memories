import Foundation

/// Signed modular catalog: every model lists its parts, so a device can install only the parts it needs.
public struct MLRemoteModelCatalogDocumentV3: Sendable, Equatable, Codable {
    public static let supportedSchemaVersion = 3

    public struct Part: Sendable, Equatable, Codable {
        public let role: String
        public let revision: String
        public let artifacts: [MLRemoteModelCatalogDocument.Artifact]

        public init(role: String, revision: String, artifacts: [MLRemoteModelCatalogDocument.Artifact]) {
            self.role = role
            self.revision = revision
            self.artifacts = artifacts
        }
    }

    public struct Model: Sendable, Equatable, Codable {
        public let id: MLModelID
        public let availability: MLRemoteModelCatalogDocumentV2.Availability?
        public let compatibilityKey: String
        public let releaseSequence: UInt64
        public let revision: String
        public let descriptor: MLRemoteModelCatalogDocumentV2.Descriptor
        public let sourceRevision: String
        public let licenseIdentifier: String
        public let role: String
        public let capabilities: [String]
        public let qualification: MLModelReleaseQualification?
        public let parts: [Part]

        public init(
            id: MLModelID,
            availability: MLRemoteModelCatalogDocumentV2.Availability? = nil,
            compatibilityKey: String,
            releaseSequence: UInt64,
            revision: String,
            descriptor: MLRemoteModelCatalogDocumentV2.Descriptor,
            sourceRevision: String,
            licenseIdentifier: String,
            role: String,
            capabilities: [String],
            qualification: MLModelReleaseQualification? = nil,
            parts: [Part]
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
            self.qualification = qualification
            self.parts = parts
        }
    }

    public let schemaVersion: Int
    public let catalogSequence: UInt64
    public let models: [Model]
    public let mlFeatures: MLFeatureStates?

    public init(
        schemaVersion: Int = supportedSchemaVersion,
        catalogSequence: UInt64,
        models: [Model],
        mlFeatures: MLFeatureStates? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.catalogSequence = catalogSequence
        self.models = models
        self.mlFeatures = mlFeatures
    }
}

public enum MLModelPartRole: String, Sendable, Hashable, Codable {
    /// The complete package. It is the artifact set of the current catalog and serves both roles below.
    case full
    case image
    case text

    /// What a part of this role provides, within what the recipe of its model offers: a dedicated part provides one
    /// capability, and the full part provides all of them.
    func capabilities(of recipe: MLModelCompatibilityRecipe) -> Set<MLModelCapability> {
        switch self {
        case .full: recipe.capabilities
        case .image: [.imageEmbedding]
        case .text: [.textEmbedding]
        }
    }
}

public enum MLModularModelCatalogError: Error, Equatable {
    case missingPart(model: String, capability: String)
    case duplicatePart(String)
    case noParts(String)
    case duplicatePartRevision(String)
    case fullPartRevisionMismatch(String)
    case partCapabilityNotInRecipe(model: String, role: String)
}

/// One installable part of a model: its role and the immutable download plan of its files.
public struct MLModelPart: Sendable, Equatable {
    public let role: MLModelPartRole
    /// What the part provides; a full part provides what the recipe of the model offers.
    public let capabilities: Set<MLModelCapability>
    public let plan: MLModelDownloadPlan
}

public struct MLModularModelEntry: Sendable, Equatable {
    public let id: MLModelID
    public let compatibilityKey: String
    public let releaseSequence: UInt64
    public let revision: String
    public let descriptor: MLModelDescriptor
    public let sourceRevision: String
    public let isRetired: Bool
    public let qualification: MLModelReleaseQualification?
    public let parts: [MLModelPart]

    /// The parts that a device must still install to provide `needs`. `installed` holds the revisions of this
    /// model that are verified on the device; a revision of another model never counts. A part provides only its own capabilities, and the full part provides all of them.
    /// Dedicated parts are preferred. When one is missing, the full part replaces them all if it covers every unmet
    /// need; otherwise the first need that nothing covers is an error.
    public func partsToInstall(
        providing needs: Set<MLModelCapability>,
        installed: Set<String>
    ) throws -> [MLModelPart] {
        let held = parts.filter { installed.contains($0.plan.revision) }
        let unmet = needs.filter { need in !held.contains { $0.capabilities.contains(need) } }
            .sorted { $0.rawValue < $1.rawValue }
        guard !unmet.isEmpty else { return [] }
        let dedicated = unmet.compactMap { need in parts.first { $0.role != .full && $0.capabilities == [need] } }
        if dedicated.count == unmet.count { return dedicated }
        if let full = parts.first(where: { $0.role == .full }) {
            if let uncovered = unmet.first(where: { !full.capabilities.contains($0) }) {
                throw MLModularModelCatalogError.missingPart(model: id.rawValue, capability: uncovered.rawValue)
            }
            return [full]
        }
        let missing = unmet.first { need in !parts.contains { $0.capabilities == [need] } } ?? unmet[0]
        throw MLModularModelCatalogError.missingPart(model: id.rawValue, capability: missing.rawValue)
    }
}

public struct MLModularModelCatalog: Sendable, Equatable {
    public let catalogSequence: UInt64
    public let models: [MLModularModelEntry]
    public let mlFeatures: MLFeatureStates
}

extension MLRemoteModelCatalogResolver {
    /// Resolve a modular document against the finite app-shipped compatibility registry.
    ///
    /// A model of a family that this app does not know is skipped, as in the current catalog. A part of a role that this
    /// app does not know is skipped, too, so a newer release can add either without freezing this reader. A model with
    /// no part of a known role is rejected, and so is everything else that the checks below name.
    public func resolve(_ document: MLRemoteModelCatalogDocumentV3) throws -> MLModularModelCatalog {
        guard document.schemaVersion == MLRemoteModelCatalogDocumentV3.supportedSchemaVersion else {
            throw MLRemoteModelCatalogError.unsupportedSchema(document.schemaVersion)
        }
        guard document.catalogSequence > 0 else {
            throw MLRemoteModelCatalogError.invalidCatalogSequence
        }

        var seenModels: Set<MLModelID> = []
        var entries: [MLModularModelEntry] = []
        for remote in document.models {
            guard seenModels.insert(remote.id).inserted else {
                throw MLRemoteModelCatalogError.duplicateModel(remote.id.rawValue)
            }
            guard let header = try validatedHeader(of: remote) else { continue }
            var seenRoles: Set<String> = []
            var seenRevisions: Set<String> = []
            var parts: [MLModelPart] = []
            for part in remote.parts {
                guard let role = MLModelPartRole(rawValue: part.role) else { continue }
                guard seenRoles.insert(part.role).inserted else {
                    throw MLModularModelCatalogError.duplicatePart(part.role)
                }
                guard Self.isSafeRevision(part.revision) else {
                    throw MLRemoteModelCatalogError.invalidRevision(part.revision)
                }
                // A revision names the content of one part, so no two parts have the same one, and the full part has
                // the revision of its model.
                guard seenRevisions.insert(part.revision).inserted else {
                    throw MLModularModelCatalogError.duplicatePartRevision(part.revision)
                }
                guard role != .full || part.revision == remote.revision else {
                    throw MLModularModelCatalogError.fullPartRevisionMismatch(remote.id.rawValue)
                }
                guard role.capabilities(of: header.recipe).isSubset(of: header.recipe.capabilities) else {
                    throw MLModularModelCatalogError.partCapabilityNotInRecipe(
                        model: remote.id.rawValue, role: part.role)
                }
                guard !part.artifacts.isEmpty else {
                    throw MLRemoteModelCatalogError.noArtifacts(remote.id.rawValue)
                }
                // The tokenizer belongs to the text side. The image side carries no sidecar.
                let plan = try makePlan(
                    id: remote.id,
                    revision: part.revision,
                    artifacts: part.artifacts,
                    recipe: header.recipe,
                    sidecars: role == .image ? [] : header.recipe.runtimeResourcePaths
                )
                parts.append(MLModelPart(role: role, capabilities: role.capabilities(of: header.recipe), plan: plan))
            }
            guard !parts.isEmpty else {
                throw MLModularModelCatalogError.noParts(remote.id.rawValue)
            }
            entries.append(
                MLModularModelEntry(
                    id: remote.id,
                    compatibilityKey: remote.compatibilityKey,
                    releaseSequence: remote.releaseSequence,
                    revision: remote.revision,
                    descriptor: header.descriptor,
                    sourceRevision: remote.sourceRevision,
                    isRetired: remote.availability == .retired,
                    qualification: remote.qualification,
                    parts: parts
                ))
        }
        return MLModularModelCatalog(
            catalogSequence: document.catalogSequence,
            models: entries,
            mlFeatures: document.mlFeatures ?? .none
        )
    }
}

extension MLRemoteModelCatalogDocumentV3.Model: MLRemoteCatalogModelHeader {}
