import Foundation
import Testing

@testable import MLSearchCore

/// The reader of the `mlFeatures` map never rejects a signed catalog. Each rule holds for every ML feature ID and for
/// the V1 catalog, which production apps read today, and the V2 catalog.
@Suite struct MLFeatureGateTests {
    enum Version: CaseIterable { case v1, v2 }

    static let features = [MLFeatureID.smartSearch, MLFeatureID(rawValue: "faces")]

    @Test(arguments: features, Version.allCases)
    func aCatalogWithoutTheMapLoadsAsBeforeAndLeavesTheFeatureAvailable(_ id: MLFeatureID, _ version: Version) throws {
        let withoutMap = try resolve(version, mlFeatures: nil)
        let withNull = try resolve(version, mlFeatures: "null")

        #expect(withoutMap.mlFeatures == .none)
        #expect(withoutMap.mlFeature(id) == .available)
        #expect(withNull.mlFeature(id) == .available)
        #expect(withoutMap.entry(for: Self.modelID)?.downloadPlan != nil, "the model plan still resolves")
    }

    @Test(arguments: features, Version.allCases)
    func aWrongTypeIgnoresOnlyItsOwnEntry(_ id: MLFeatureID, _ version: Version) throws {
        let other = id == .smartSearch ? "faces" : "smartSearch"
        for map in [#"7"#, #"[1]"#, #""paused""#] {
            let catalog = try resolve(version, mlFeatures: map)
            #expect(catalog.mlFeature(id) == .available)
            #expect(catalog.entry(for: Self.modelID)?.downloadPlan != nil)
        }
        for entry in [#""paused""#, #"{"state":1}"#, #"{"state":"paused","notice":"text"}"#] {
            let catalog = try resolve(
                version,
                mlFeatures: #"{"\#(id.rawValue)":\#(entry),"\#(other)":{"state":"paused","notice":{"en":"E"}}}"#)
            #expect(catalog.mlFeature(id) == .available)
            #expect(catalog.mlFeature(MLFeatureID(rawValue: other)) == .paused(notice: "E"))
        }
    }

    @Test(arguments: features, Version.allCases)
    func anUnknownStateMeansAvailable(_ id: MLFeatureID, _ version: Version) throws {
        let catalog = try resolve(version, mlFeatures: #"{"\#(id.rawValue)":{"state":"stopped","notice":{"en":"E"}}}"#)

        #expect(catalog.mlFeature(id) == .available)
    }

    @Test(arguments: features, Version.allCases)
    func aTextInAnUnknownLanguageIsNeverShown(_ id: MLFeatureID, _ version: Version) throws {
        func notice(_ texts: String, languages: [String]) throws -> MLFeatureAvailability {
            try resolve(version, mlFeatures: #"{"\#(id.rawValue)":{"state":"paused","notice":\#(texts)}}"#)
                .mlFeatures.availability(of: id, preferredLanguages: languages)
        }

        #expect(try notice(#"{"fr":"F"}"#, languages: ["de"]) == .paused(notice: nil))
        #expect(try notice(#"{"fr":"F","en":"E"}"#, languages: ["de"]) == .paused(notice: "E"))
        #expect(try notice(#"{"DE":" D ","en":"E"}"#, languages: ["de"]) == .paused(notice: "D"))
        #expect(try notice(#"{"de":5,"en":"E"}"#, languages: ["de-AT"]) == .paused(notice: "E"))
        #expect(try notice(#"{"de":"D","en":"E"}"#, languages: ["en"]) == .paused(notice: "E"))
    }

    @Test(arguments: features, Version.allCases)
    func extraUnknownFieldsAreIgnored(_ id: MLFeatureID, _ version: Version) throws {
        let catalog = try resolve(
            version,
            mlFeatures: #"{"futureFeature":{"state":"paused","since":3},"\#(id.rawValue)":{"state":"paused","#
                + #""notice":{"en":"E"},"until":"later"}}"#,
            extraTopLevel: #","futureCatalogField":{"any":[1,2]}"#
        )

        #expect(catalog.mlFeatures.availability(of: id, preferredLanguages: ["en"]) == .paused(notice: "E"))
        #expect(catalog.entry(for: Self.modelID)?.downloadPlan != nil)
    }

    @Test(arguments: features, Version.allCases)
    func aLaterCatalogWithoutTheEntryEndsThePause(_ id: MLFeatureID, _ version: Version) throws {
        let paused = try resolve(version, mlFeatures: #"{"\#(id.rawValue)":{"state":"paused","notice":{"en":"E"}}}"#)
        let removed = try resolve(version, mlFeatures: nil)
        let emptied = try resolve(version, mlFeatures: "{}")

        #expect(paused.mlFeatures.availability(of: id, preferredLanguages: ["en"]) == .paused(notice: "E"))
        #expect(removed.mlFeature(id) == .available)
        #expect(emptied.mlFeature(id) == .available)
    }

    // MARK: - Fixture

    private static let modelID = MLModelCatalogEntry.tinyCLIPVit40M.id

    /// A signed-catalog body as the release tool writes it, with an optional raw `mlFeatures` value.
    private func resolve(
        _ version: Version, mlFeatures: String?, extraTopLevel: String = ""
    ) throws -> MLModelCatalog {
        let map = mlFeatures.map { #","mlFeatures":\#($0)"# } ?? ""
        let resolver = MLRemoteModelCatalogResolver(
            trustedCatalog: .builtIn,
            allowedBaseURL: URL(string: "https://models.oncloud.at/models/")!
        )
        let artifacts = #"""
            [{"bytes":123,"path":"TinyCLIP.mlmodelc/weights.bin","sha256":"\#(String(repeating: "a", count: 64))",\#
            "url":"https://models.oncloud.at/models/tinyclip/r4/weights.bin"}]
            """#
        if version == .v1 {
            let json = #"""
                {"models":[{"artifacts":\#(artifacts),"id":"tinyclip-vit-40m-32-text-19m","revision":"r4"}],\#
                "schemaVersion":1\#(map)\#(extraTopLevel)}
                """#
            return try resolver.resolve(JSONDecoder().decode(MLRemoteModelCatalogDocument.self, from: Data(json.utf8)))
        }
        let json = #"""
            {"catalogSequence":4,"models":[{"artifacts":\#(artifacts),\#
            "capabilities":["imageEmbedding","textEmbedding"],"compatibilityKey":"clip-dual-encoder-v1",\#
            "descriptor":{"embeddingDimension":512,"identifier":"tinyclip-vit-40m-32-text-19m","version":1},\#
            "id":"tinyclip-vit-40m-32-text-19m","licenseIdentifier":"MIT","releaseSequence":4,"revision":"r4",\#
            "role":"dualEncoder","sourceRevision":"\#(String(repeating: "b", count: 40))"}],"schemaVersion":2\#(map)\#(extraTopLevel)}
            """#
        return try resolver.resolve(JSONDecoder().decode(MLRemoteModelCatalogDocumentV2.self, from: Data(json.utf8)))
    }
}
