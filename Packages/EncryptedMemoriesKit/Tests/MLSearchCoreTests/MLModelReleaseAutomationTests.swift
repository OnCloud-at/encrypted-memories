import CryptoKit
import Foundation
import Testing

@Suite(.serialized, CompiledReleaseScript()) struct MLModelReleaseAutomationTests {
    @Test func activePointerVerifierRejectsATamperedSignature() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let release = try runRelease(fixture)
        #expect(release.status == 0, Comment(rawValue: release.error))

        let keys = try trustedKeys(fixture).path
        let verifier = Self.repositoryRoot.appendingPathComponent("scripts/verify-ml-catalog-signature.swift")
        let pointerURL = fixture.output.appendingPathComponent("active-pair.json")
        let accepted = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["swift", verifier.path, "--keys", keys, "--pointer", pointerURL.path]
        )
        #expect(accepted.status == 0, Comment(rawValue: accepted.error))

        var pointer = try Self.loadJSON(pointerURL)
        pointer["signature"] = Data(repeating: 0, count: 4627).base64EncodedString()
        let tamperedURL = fixture.root.appendingPathComponent("tampered-active-pair.json")
        try Self.writeJSON(pointer, to: tamperedURL)
        let rejected = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["swift", verifier.path, "--keys", keys, "--pointer", tamperedURL.path]
        )
        #expect(rejected.status != 0)
        #expect(rejected.error.contains("Active pointer signature is invalid"))
    }

    @Test func signingSeedOutsideTheTrustedKeyListIsRefused() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let result = try runRelease(fixture, signingKeyListed: false)

        #expect(result.status != 0)
        #expect(result.error.contains("The signing key is not in the trusted catalog key list"))
        #expect(!FileManager.default.fileExists(atPath: fixture.output.appendingPathComponent("active-pair.json").path))
    }

    @Test func keyHelperPrintsOnlyTheSeedAndWritesItsPublicKey() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-catalog-key-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = Self.repositoryRoot.appendingPathComponent("scripts/generate-ml-catalog-key.swift")
        let publicKeyURL = root.appendingPathComponent("catalog-key.pub")

        let generated = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: ["swift", helper.path, publicKeyURL.path])

        #expect(generated.status == 0, Comment(rawValue: generated.error))
        let lines = generated.output.split(separator: "\n")
        #expect(lines.count == 1)
        let seed = try #require(lines.first.flatMap { Data(base64Encoded: String($0)) })
        #expect(seed.count == 32)
        let publicKey = try MLDSA87.PrivateKey(seedRepresentation: seed, publicKey: nil).publicKey
        let written = try String(contentsOf: publicKeyURL, encoding: .utf8)
        #expect(written == publicKey.rawRepresentation.base64EncodedString() + "\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["catalog-key.pub"])

        let repeated = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: ["swift", helper.path, publicKeyURL.path])
        #expect(repeated.status != 0)
        #expect(repeated.output.isEmpty)
        #expect(try String(contentsOf: publicKeyURL, encoding: .utf8) == written)
    }

    @Test func readinessCheckNeedsTheActiveAndTheReserveKeyAndAListedSeed() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let verifier = Self.repositoryRoot.appendingPathComponent("scripts/verify-ml-catalog-signature.swift")
        let reserve: [String: Any] = [
            "algorithm": "ml-dsa-87",
            "publicKey": try MLDSA87.PrivateKey().publicKey.rawRepresentation.base64EncodedString(),
        ]
        func check(_ keys: URL) throws -> (status: Int32, output: String, error: String) {
            try Self.run(
                executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
                arguments: ["swift", verifier.path, "--keys", keys.path, "--signing-seed", fixture.signingSeed.path])
        }

        let activeOnly = try check(trustedKeys(fixture))
        #expect(activeOnly.status != 0)
        #expect(activeOnly.error.contains("it needs the active and the reserve key"))

        let both = try check(trustedKeys(fixture, legacy: [reserve]))
        #expect(both.status == 0, Comment(rawValue: both.error))
        let seed = try Data(contentsOf: fixture.signingSeed).base64EncodedString()
        #expect(!both.output.contains(seed) && !both.error.contains(seed))

        let other = try check(trustedKeys(fixture, legacy: [reserve], listSigningKey: false))
        #expect(other.status != 0)
        #expect(other.error.contains("does not match a listed ML-DSA-87 key"))
    }

    @Test func verifierAcceptsTheLegacyKeyOnlyForItsPinnedCatalog() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let verifier = Self.repositoryRoot.appendingPathComponent("scripts/verify-ml-catalog-signature.swift")
        let legacyKey = Curve25519.Signing.PrivateKey()
        let pinned = Data("published catalog".utf8)
        let other = Data("new catalog".utf8)
        let keys = try trustedKeys(
            fixture,
            legacy: [
                [
                    "algorithm": "ed25519", "publicKey": legacyKey.publicKey.rawRepresentation.base64EncodedString(),
                    "documents": [Self.sha256(pinned)],
                ]
            ])
        func verify(_ document: Data) throws -> Int32 {
            let catalog = fixture.root.appendingPathComponent("catalog-\(UUID().uuidString).json")
            let signature = fixture.root.appendingPathComponent("catalog-\(UUID().uuidString).sig")
            try document.write(to: catalog)
            try legacyKey.signature(for: document).write(to: signature)
            return try Self.run(
                executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
                arguments: ["swift", verifier.path, "--keys", keys.path, catalog.path, signature.path]
            ).status
        }

        #expect(try verify(pinned) == 0)
        #expect(try verify(other) != 0)
    }

    @Test func everyToolRejectsAListWithAnInvalidKeyOfAKnownAlgorithm() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let invalid: [String: Any] = ["algorithm": "ml-dsa-87", "publicKey": Data(count: 31).base64EncodedString()]
        let unknown: [String: Any] = ["algorithm": "future-algorithm", "publicKey": "AA=="]
        let message = "The trusted catalog key list holds an invalid key of a known algorithm"

        // The app skips an unknown algorithm, so the tools accept it too.
        let release = try runRelease(fixture, legacyKeys: [unknown])
        #expect(release.status == 0, Comment(rawValue: release.error))

        let rejectedRelease = try runRelease(fixture, legacyKeys: [invalid])
        #expect(rejectedRelease.status != 0)
        #expect(rejectedRelease.error.contains(message))

        let keys = try trustedKeys(fixture, legacy: [invalid])
        let rollback = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: [
                "swift", Self.repositoryRoot.appendingPathComponent("scripts/prepare-ml-model-rollback.swift").path,
                "--catalog-v1", fixture.output.appendingPathComponent("catalog-v1.json").path,
                "--catalog-v2", fixture.output.appendingPathComponent("catalog-v2.json").path,
                "--signing-seed", fixture.signingSeed.path,
                "--trusted-keys", keys.path,
                "--output", fixture.root.appendingPathComponent("rollback", isDirectory: true).path,
                "--catalog-sequence", "2",
                "--repository-revision", String(repeating: "d", count: 40),
                "--released-at", "2026-08-25T21:00:00Z",
                "--source-pair", String(repeating: "e", count: 64),
            ]
        )
        #expect(rollback.status != 0)
        #expect(rollback.error.contains(message))

        let verify = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: [
                "swift", Self.repositoryRoot.appendingPathComponent("scripts/verify-ml-catalog-signature.swift").path,
                "--keys", keys.path, "--pointer", fixture.output.appendingPathComponent("active-pair.json").path,
            ]
        )
        #expect(verify.status != 0)
        #expect(verify.error.contains(message))
    }

    @Test func tamperedArtifactManifestIsRejectedBeforeSigning() throws {
        let fixture = try makeFixture(manifestHash: String(repeating: "0", count: 64))
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let result = try runRelease(fixture)

        #expect(result.status != 0)
        #expect(result.error.contains("Artifact manifest hash/size mismatch"))
        #expect(!FileManager.default.fileExists(atPath: fixture.output.appendingPathComponent("catalog-v1.json").path))
    }

    @Test func candidateWithoutDeviceReportIsRejectedBeforeSigning() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let result = try runRelease(fixture, includeQualification: false)

        #expect(result.status != 0)
        #expect(result.error.contains("Missing required file"))
        #expect(!FileManager.default.fileExists(atPath: fixture.output.appendingPathComponent("catalog-v1.json").path))
    }

    @Test func failedPhysicalDeviceGateIsRejected() throws {
        for face in [false, true] {
            let fixture = try makeFixture(runtimeIOSPhysical: false, face: face)
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let result = try runRelease(fixture, allowEmptyV1: face)
            #expect(result.status != 0)
            #expect(result.error.contains("Qualification gate failed"))
        }
    }

    @Test func modelPackageCandidateIsAccepted() throws {
        let fixture = try makeFixture(modelPackageExtension: "mlpackage")
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        func rejectMissingEvidence(_ candidate: Fixture, fields: [String]) throws {
            let url = candidate.qualification.appendingPathComponent("\(candidate.modelID).json")
            let report = try Self.loadJSON(url)
            for field in fields {
                var incomplete = report
                if field == "textP95Milliseconds" {
                    incomplete.removeValue(forKey: field)
                } else {
                    var gates = try #require(report["gates"] as? [String: Bool])
                    gates.removeValue(forKey: field)
                    incomplete["gates"] = gates
                }
                try Self.writeJSON(incomplete, to: url)
                let rejected = try runRelease(candidate, allowEmptyV1: true)
                #expect(rejected.status != 0, "Accepted missing \(field)")
                #expect(rejected.error.contains("Qualification gate failed"))
            }
            try Self.writeJSON(report, to: url)
        }

        try rejectMissingEvidence(fixture, fields: ["textP95Milliseconds", "modelTokenizerPair"])
        let result = try runRelease(fixture)

        #expect(result.status == 0, Comment(rawValue: result.error))
        let catalog = try Self.loadJSON(fixture.output.appendingPathComponent("catalog-v2.json"))
        let models = try #require(catalog["models"] as? [[String: Any]])
        let artifacts = try #require(models.first?["artifacts"] as? [[String: Any]])
        #expect(artifacts.contains { ($0["path"] as? String)?.hasPrefix("SigLIP2.mlpackage/") == true })

        let face = try makeFixture(face: true)
        defer { try? FileManager.default.removeItem(at: face.root) }
        try Data(contentsOf: fixture.signingSeed).write(to: face.signingSeed)
        try rejectMissingEvidence(face, fields: ["faceQuality"])
        let combined = try runRelease(face, sequence: 2, previousOutput: fixture.output, modularCatalog: true)
        try #require(combined.status == 0, Comment(rawValue: combined.error))
        for version in [2, 3] {
            let document = try Self.loadJSON(face.output.appendingPathComponent("catalog-v\(version).json"))
            let entries = try #require(document["models"] as? [[String: Any]])
            let region = try #require(entries.first { $0["id"] as? String == face.modelID })
            let search = try #require(entries.first { $0["id"] as? String == fixture.modelID })
            #expect(region["qualification"] == nil)
            #expect((search["qualification"] as? [String: Any])?["textP95Milliseconds"] as? Double == 5)
        }
    }

    @Test func duplicateManifestPathsAreRejectedWithoutCrashing() throws {
        let fixture = try makeFixture(duplicateManifestPath: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let result = try runRelease(fixture)

        #expect(result.status != 0)
        #expect(result.error.contains("Artifact manifest contains duplicate paths"))
    }

    @Test func nextReleaseMergesTheVerifiedCatalogPairAtTheNextSequence() throws {
        let first = try makeFixture(modelPayload: "compiled-model-v1")
        let second = try makeFixture(descriptorVersion: 2, modelPayload: "compiled-model-v2")
        defer {
            try? FileManager.default.removeItem(at: first.root)
            try? FileManager.default.removeItem(at: second.root)
        }
        try Data(contentsOf: first.signingSeed).write(to: second.signingSeed, options: .atomic)
        let firstResult = try runRelease(first)
        #expect(firstResult.status == 0, Comment(rawValue: firstResult.error))

        let secondResult = try runRelease(second, sequence: 2, previousOutput: first.output)

        #expect(secondResult.status == 0, Comment(rawValue: secondResult.error))
        let firstCatalog = try Self.loadJSON(first.output.appendingPathComponent("catalog-v2.json"))
        let secondCatalog = try Self.loadJSON(second.output.appendingPathComponent("catalog-v2.json"))
        #expect(firstCatalog["catalogSequence"] as? Int == 1)
        #expect(secondCatalog["catalogSequence"] as? Int == 2)
        let firstModels = try #require(firstCatalog["models"] as? [[String: Any]])
        let secondModels = try #require(secondCatalog["models"] as? [[String: Any]])
        let firstRevision = try #require(firstModels.first?["revision"] as? String)
        let secondRevision = try #require(secondModels.first?["revision"] as? String)
        #expect(firstRevision != secondRevision)
        #expect(firstModels.first?["releaseSequence"] as? Int == 1)
        #expect(secondModels.first?["releaseSequence"] as? Int == 2)
        let secondDescriptor = try #require(secondModels.first?["descriptor"] as? [String: Any])
        #expect(secondDescriptor["version"] as? Int == 2)
        // Shipped apps verify the root catalog-v1 with the legacy key, so a release never writes it.
        let publisher = try String(contentsOf: second.output.appendingPathComponent("publish-r2.sh"), encoding: .utf8)
        for name in ["catalog-v1.json", "catalog-v1.sig"] {
            #expect(!publisher.contains("publish_catalog_mirror '\(name)'"), "the publisher writes the root \(name)")
        }
    }

    @Test func mlFeatureStatesPublishAloneStayUntilChangedAndNeedAnEnglishNotice() throws {
        let first = try makeFixture(modelPayload: "compiled-model-v1")
        let pause = try makeFixture()
        let next = try makeFixture(descriptorVersion: 2, modelPayload: "compiled-model-v2")
        let invalid = try makeFixture()
        let lift = try makeFixture()
        let migration = try makeFixture()
        let fixtures = [first, pause, next, invalid, lift, migration]
        defer { fixtures.forEach { try? FileManager.default.removeItem(at: $0.root) } }
        for fixture in fixtures.dropFirst() {
            try Data(contentsOf: first.signingSeed).write(to: fixture.signingSeed, options: .atomic)
        }
        // Apps read the V1 or the V2 catalog, so both must carry the same map.
        func features(_ output: URL) throws -> [String: Any]? {
            let v1 = try Self.loadJSON(output.appendingPathComponent("catalog-v1.json"))["mlFeatures"] as? NSDictionary
            let v2 = try Self.loadJSON(output.appendingPathComponent("catalog-v2.json"))["mlFeatures"] as? NSDictionary
            #expect(v1 == v2)
            return v2 as? [String: Any]
        }
        func write(_ mlFeatures: [String: Any], to fixture: Fixture) throws {
            try Self.writeJSON(
                ["schemaVersion": 1, "mlFeatures": mlFeatures],
                to: fixture.root.appendingPathComponent("ml-features.json"))
        }
        let firstResult = try runRelease(first)
        #expect(firstResult.status == 0, Comment(rawValue: firstResult.error))
        #expect(try features(first.output) == nil)

        try write(["smartSearch": ["state": "paused", "notice": ["en": "Paused", "de": "Pausiert"]]], to: pause)
        let pauseResult = try runRelease(pause, sequence: 2, previousOutput: first.output, includeModel: false)
        // Production holds only a signed V1 catalog today: a pause alone starts the pair at sequence 1.
        try write(["smartSearch": ["state": "paused", "notice": ["en": "Paused"]]], to: migration)
        let migrationResult = try runRelease(
            migration,
            previousV1Only: (
                first.output.appendingPathComponent("catalog-v1.json"),
                first.output.appendingPathComponent("catalog-v1.sig")
            ), includeModel: false)
        #expect(migrationResult.status == 0, Comment(rawValue: migrationResult.error))
        #expect((try features(migration.output)?["smartSearch"] as? [String: Any])?["state"] as? String == "paused")
        #expect(pauseResult.status == 0, Comment(rawValue: pauseResult.error))
        let paused = try #require(try features(pause.output)?["smartSearch"] as? [String: Any])
        #expect(paused["state"] as? String == "paused")

        // A model release without the file keeps the pause of the previous signed catalog.
        let nextResult = try runRelease(next, sequence: 3, previousOutput: pause.output)
        #expect(nextResult.status == 0, Comment(rawValue: nextResult.error))
        #expect((try features(next.output)?["smartSearch"] as? [String: Any])?["state"] as? String == "paused")

        try write(["smartSearch": ["state": "paused", "notice": ["de": "Pausiert"]]], to: invalid)
        let invalidResult = try runRelease(invalid, sequence: 4, previousOutput: next.output, includeModel: false)
        #expect(invalidResult.status != 0)
        #expect(invalidResult.error.contains("needs an English notice"))

        // An empty map ends every pause.
        try write([:], to: lift)
        let liftResult = try runRelease(lift, sequence: 4, previousOutput: next.output, includeModel: false)
        #expect(liftResult.status == 0, Comment(rawValue: liftResult.error))
        #expect(try features(lift.output) == nil)
    }

    @Test func retirementOnlyCandidateRejectsRemovingTheFinalV1Model() throws {
        let first = try makeFixture()
        let retirement = try makeFixture()
        defer {
            try? FileManager.default.removeItem(at: first.root)
            try? FileManager.default.removeItem(at: retirement.root)
        }
        try Data(contentsOf: first.signingSeed).write(to: retirement.signingSeed, options: .atomic)

        let firstResult = try runRelease(first)
        #expect(firstResult.status == 0, Comment(rawValue: firstResult.error))

        let retirementResult = try runRelease(
            retirement,
            sequence: 2,
            previousOutput: first.output,
            includeModel: false,
            retiredModelIDs: ["siglip2-base-patch16-256"]
        )
        #expect(retirementResult.status != 0)
        #expect(retirementResult.error.contains("Retirement would remove the final V1 model"))
    }

    private static var strictReaders: [String: [[String: Any]]] {
        ["production": [["apps": "Fixture", "recipes": ["siglip-dual-encoder-v1"]]], "preview": []]
    }

    @Test func retirementRespectsTheConfiguredReaders() throws {
        let first = try makeFixture()
        let retirement = try makeFixture()
        defer {
            try? FileManager.default.removeItem(at: first.root)
            try? FileManager.default.removeItem(at: retirement.root)
        }
        try Data(contentsOf: first.signingSeed).write(to: retirement.signingSeed, options: .atomic)
        let firstResult = try runRelease(first)
        #expect(firstResult.status == 0, Comment(rawValue: firstResult.error))

        let strictURL = retirement.root.appendingPathComponent("strict.json")
        var file = try Self.loadJSON(
            Self.repositoryRoot.appendingPathComponent("Tools/MLModels/catalog-compatibility.json"))
        file["strictReaders"] = Self.strictReaders
        try Self.writeJSON(file, to: strictURL)
        let strict = try runRelease(
            retirement,
            sequence: 2,
            previousOutput: first.output,
            includeModel: false,
            retiredModelIDs: ["siglip2-base-patch16-256"],
            allowEmptyV1: true, compatibility: strictURL
        )
        #expect(strict.status != 0)
        #expect(strict.error.contains("lose model siglip2-base-patch16-256"))

        let production = try runRelease(
            retirement,
            sequence: 2,
            previousOutput: first.output,
            includeModel: false,
            retiredModelIDs: ["siglip2-base-patch16-256"],
            allowEmptyV1: true
        )
        #expect(production.status == 0, Comment(rawValue: production.error))
        let catalog = try Self.loadJSON(retirement.output.appendingPathComponent("catalog-v2.json"))
        let models = try #require(catalog["models"] as? [[String: Any]])
        #expect(models.first?["availability"] as? String == "retired")
    }

    @Test func aNewRecipeRespectsTheConfiguredReaders() throws {
        let fixture = try makeFixture(modelID: "siglip-next", compatibilityKey: "siglip-dual-encoder-v2")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var compatibility = try Self.loadJSON(
            Self.repositoryRoot.appendingPathComponent("Tools/MLModels/catalog-compatibility.json")
        )
        var recipes = try #require(compatibility["recipes"] as? [[String: Any]])
        var nextRecipe = try #require(recipes.first { $0["key"] as? String == "siglip-dual-encoder-v1" })
        nextRecipe["key"] = "siglip-dual-encoder-v2"
        recipes.append(nextRecipe)
        compatibility["recipes"] = recipes
        let compatibilityURL = fixture.root.appendingPathComponent("catalog-compatibility.json")
        try Self.writeJSON(compatibility, to: compatibilityURL)

        let strictURL = fixture.root.appendingPathComponent("strict.json")
        compatibility["strictReaders"] = Self.strictReaders
        try Self.writeJSON(compatibility, to: strictURL)
        let strict = try runRelease(fixture, allowEmptyV1: true, compatibility: strictURL)
        #expect(strict.status != 0)
        #expect(strict.error.contains("model siglip-next uses unknown recipe siglip-dual-encoder-v2"))

        let preview = try runRelease(fixture, channel: "preview", allowEmptyV1: true, compatibility: strictURL)
        #expect(preview.status == 0, Comment(rawValue: preview.error))
        try FileManager.default.removeItem(at: fixture.output)
        let production = try runRelease(fixture, allowEmptyV1: true, compatibility: compatibilityURL)
        #expect(production.status == 0, Comment(rawValue: production.error))
        let catalog = try Self.loadJSON(fixture.output.appendingPathComponent("catalog-v2.json"))
        let models = try #require(catalog["models"] as? [[String: Any]])
        #expect(models.first?["compatibilityKey"] as? String == "siglip-dual-encoder-v2")
    }

    @Test func v1OnlyMigrationPreservesEveryLegacyModelInV2() throws {
        let first = try makeFixture()
        let migration = try makeFixture(descriptorVersion: 2, modelPayload: "compiled-model-migration")
        defer {
            try? FileManager.default.removeItem(at: first.root)
            try? FileManager.default.removeItem(at: migration.root)
        }
        try Data(contentsOf: first.signingSeed).write(to: migration.signingSeed, options: .atomic)

        let firstResult = try runRelease(first)
        #expect(firstResult.status == 0, Comment(rawValue: firstResult.error))

        var previousV1 = try Self.loadJSON(first.output.appendingPathComponent("catalog-v1.json"))
        let tinyArtifact: [String: Any] = [
            "path": "TinyCLIP.mlmodelc/weights.bin",
            "url":
                "https://models.oncloud.at/models/tinyclip-vit-40m-32-text-19m/legacy-tiny/TinyCLIP.mlmodelc/weights.bin",
            "sha256": String(repeating: "a", count: 64),
            "bytes": 12,
        ]
        let existingModels = try #require(previousV1["models"] as? [[String: Any]])
        previousV1["models"] =
            existingModels + [
                [
                    "id": "tinyclip-vit-40m-32-text-19m",
                    "revision": "legacy-tiny",
                    "artifacts": [tinyArtifact],
                ]
            ]
        let previousV1URL = first.root.appendingPathComponent("previous-catalog-v1.json")
        let previousV1Data = try JSONSerialization.data(
            withJSONObject: previousV1, options: [.prettyPrinted, .sortedKeys])
        try previousV1Data.write(to: previousV1URL)
        let legacyKey = Curve25519.Signing.PrivateKey()
        let previousSignatureURL = first.root.appendingPathComponent("previous-catalog-v1.sig")
        try legacyKey.signature(for: previousV1Data).write(to: previousSignatureURL)
        let legacyEntry: (Data) -> [String: Any] = { document in
            [
                "algorithm": "ed25519", "publicKey": legacyKey.publicKey.rawRepresentation.base64EncodedString(),
                "documents": [Self.sha256(document)],
            ]
        }

        // The legacy key verifies only the catalog that its entry pins.
        let unpinned = try runRelease(
            migration,
            previousV1Only: (previousV1URL, previousSignatureURL),
            legacyKeys: [legacyEntry(Data("another catalog".utf8))]
        )
        #expect(unpinned.status != 0)
        #expect(unpinned.error.contains("Previous catalog signature verification failed"))

        let migrationResult = try runRelease(
            migration,
            previousV1Only: (previousV1URL, previousSignatureURL),
            legacyKeys: [legacyEntry(previousV1Data)]
        )
        #expect(migrationResult.status == 0, Comment(rawValue: migrationResult.error))
        let migratedV1 = try Self.loadJSON(migration.output.appendingPathComponent("catalog-v1.json"))
        let migratedV2 = try Self.loadJSON(migration.output.appendingPathComponent("catalog-v2.json"))
        #expect(migratedV2["catalogSequence"] as? Int == 1)
        let v1Models = try #require(migratedV1["models"] as? [[String: Any]])
        let v2Models = try #require(migratedV2["models"] as? [[String: Any]])
        #expect(
            Set(v1Models.compactMap { $0["id"] as? String })
                == Set([
                    "siglip2-base-patch16-256", "tinyclip-vit-40m-32-text-19m",
                ]))
        #expect(
            Set(v2Models.compactMap { $0["id"] as? String })
                == Set([
                    "siglip2-base-patch16-256", "tinyclip-vit-40m-32-text-19m",
                ]))
        let tinyV1 = try #require(v1Models.first { $0["id"] as? String == "tinyclip-vit-40m-32-text-19m" })
        let tinyV2 = try #require(v2Models.first { $0["id"] as? String == "tinyclip-vit-40m-32-text-19m" })
        let tinyV1Revision = try #require(tinyV1["revision"] as? String)
        #expect(tinyV2["revision"] as? String == tinyV1Revision)
        let tinyV1Artifacts = try #require(tinyV1["artifacts"] as? [[String: Any]])
        let tinyV2Artifacts = try #require(tinyV2["artifacts"] as? [[String: Any]])
        #expect(tinyV2Artifacts.count == tinyV1Artifacts.count)
        #expect(tinyV2Artifacts.first?["sha256"] as? String == tinyV1Artifacts.first?["sha256"] as? String)
    }

    @Test func v1OnlyMigrationRejectsAnArtifactPlanThatCannotBeReused() throws {
        let first = try makeFixture()
        let migration = try makeFixture(descriptorVersion: 2, modelPayload: "compiled-model-migration")
        defer {
            try? FileManager.default.removeItem(at: first.root)
            try? FileManager.default.removeItem(at: migration.root)
        }
        try Data(contentsOf: first.signingSeed).write(to: migration.signingSeed, options: .atomic)

        let firstResult = try runRelease(first)
        #expect(firstResult.status == 0, Comment(rawValue: firstResult.error))
        var previousV1 = try Self.loadJSON(first.output.appendingPathComponent("catalog-v1.json"))
        var models = try #require(previousV1["models"] as? [[String: Any]])
        var model = try #require(models.first)
        var artifacts = try #require(model["artifacts"] as? [[String: Any]])
        artifacts[0]["url"] = "https://models.oncloud.at/models/not-the-catalog-path"
        model["artifacts"] = artifacts
        models[0] = model
        previousV1["models"] = models
        let previousV1URL = first.root.appendingPathComponent("previous-catalog-v1.json")
        let previousV1Data = try JSONSerialization.data(
            withJSONObject: previousV1, options: [.prettyPrinted, .sortedKeys])
        try previousV1Data.write(to: previousV1URL)
        let legacyKey = Curve25519.Signing.PrivateKey()
        let previousSignatureURL = first.root.appendingPathComponent("previous-catalog-v1.sig")
        try legacyKey.signature(for: previousV1Data).write(to: previousSignatureURL)

        let migrationResult = try runRelease(
            migration,
            previousV1Only: (previousV1URL, previousSignatureURL),
            legacyKeys: [
                [
                    "algorithm": "ed25519", "publicKey": legacyKey.publicKey.rawRepresentation.base64EncodedString(),
                    "documents": [Self.sha256(previousV1Data)],
                ]
            ]
        )
        #expect(migrationResult.status != 0)
        #expect(migrationResult.error.contains("cannot safely reuse artifact metadata"))
    }

    @Test func changedWeightsRequireTheNextDescriptorVersion() throws {
        let first = try makeFixture(modelPayload: "compiled-model-v1")
        let second = try makeFixture(modelPayload: "compiled-model-v2")
        defer {
            try? FileManager.default.removeItem(at: first.root)
            try? FileManager.default.removeItem(at: second.root)
        }
        try Data(contentsOf: first.signingSeed).write(to: second.signingSeed, options: .atomic)
        let firstResult = try runRelease(first)
        #expect(firstResult.status == 0, Comment(rawValue: firstResult.error))

        let secondResult = try runRelease(second, sequence: 2, previousOutput: first.output)

        #expect(secondResult.status != 0)
        #expect(secondResult.error.contains("must increment descriptorVersion by one"))
    }

    @Test func unchangedCandidateRequiresAnExplicitRecoveryRelease() throws {
        let first = try makeFixture()
        let retry = try makeFixture()
        defer {
            try? FileManager.default.removeItem(at: first.root)
            try? FileManager.default.removeItem(at: retry.root)
        }
        try Data(contentsOf: first.signingSeed).write(to: retry.signingSeed, options: .atomic)
        let firstResult = try runRelease(first)
        #expect(firstResult.status == 0, Comment(rawValue: firstResult.error))

        let rejected = try runRelease(retry, sequence: 2, previousOutput: first.output)
        #expect(rejected.status != 0)
        #expect(rejected.error.contains("does not change model"))

        let recovery = try runRelease(
            retry,
            sequence: 2,
            previousOutput: first.output,
            allowUnchangedCandidate: true
        )
        #expect(recovery.status == 0, Comment(rawValue: recovery.error))
        let catalog = try Self.loadJSON(retry.output.appendingPathComponent("catalog-v2.json"))
        let models = try #require(catalog["models"] as? [[String: Any]])
        #expect(models.first?["releaseSequence"] as? Int == 2)
    }

    @Test func rollbackCreatesANewForwardSequenceForBothCatalogs() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let release = try runRelease(fixture)
        #expect(release.status == 0, Comment(rawValue: release.error))

        let rollbackOutput = fixture.root.appendingPathComponent("rollback", isDirectory: true)
        let script = Self.repositoryRoot.appendingPathComponent("scripts/prepare-ml-model-rollback.swift")
        let sourcePair = try String(
            contentsOf: fixture.output.appendingPathComponent("release-pair.sha256"),
            encoding: .utf8
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        func rollback(keys: URL) throws -> (status: Int32, output: String, error: String) {
            try Self.run(
                executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
                arguments: [
                    "swift", script.path,
                    "--catalog-v1", fixture.output.appendingPathComponent("catalog-v1.json").path,
                    "--catalog-v2", fixture.output.appendingPathComponent("catalog-v2.json").path,
                    "--signing-seed", fixture.signingSeed.path,
                    "--trusted-keys", keys.path,
                    "--output", rollbackOutput.path,
                    "--catalog-sequence", "2",
                    "--repository-revision", String(repeating: "d", count: 40),
                    "--released-at", "2026-08-25T21:00:00Z",
                    "--source-pair", sourcePair,
                ]
            )
        }

        let unlisted = try rollback(keys: trustedKeys(fixture, listSigningKey: false))
        #expect(unlisted.status != 0)
        #expect(unlisted.error.contains("The signing key is not in the trusted catalog key list"))

        let result = try rollback(keys: trustedKeys(fixture))
        #expect(result.status == 0, Comment(rawValue: result.error))
        let oldV1 = try Data(contentsOf: fixture.output.appendingPathComponent("catalog-v1.json"))
        let rollbackV1 = try Data(contentsOf: rollbackOutput.appendingPathComponent("catalog-v1.json"))
        #expect(oldV1 == rollbackV1)
        let rollbackV2 = try Self.loadJSON(rollbackOutput.appendingPathComponent("catalog-v2.json"))
        #expect(rollbackV2["catalogSequence"] as? Int == 2)
        let rollbackModels = try #require(rollbackV2["models"] as? [[String: Any]])
        #expect(rollbackModels.first?["releaseSequence"] as? Int == 2)
        let pair = try Self.loadJSON(rollbackOutput.appendingPathComponent("release-pair.json"))
        #expect(pair["rollbackSourcePair"] as? String == sourcePair)
    }

    @Test func rollbackPreservesOptionalAvailabilityAndVerifiesRetiredRows() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let release = try runRelease(fixture)
        #expect(release.status == 0, Comment(rawValue: release.error))

        var catalog = try Self.loadJSON(fixture.output.appendingPathComponent("catalog-v2.json"))
        var catalogModels = try #require(catalog["models"] as? [[String: Any]])
        var active = try #require(catalogModels.first)
        active.removeValue(forKey: "availability")
        var retired = active
        retired["id"] = "retired-model"
        retired["availability"] = "retired"
        catalogModels = [active, retired]
        catalog["models"] = catalogModels
        try Self.writeJSON(catalog, to: fixture.output.appendingPathComponent("catalog-v2.json"))

        let rollbackOutput = fixture.root.appendingPathComponent("rollback-retired", isDirectory: true)
        let script = Self.repositoryRoot.appendingPathComponent("scripts/prepare-ml-model-rollback.swift")
        let sourcePair = try String(
            contentsOf: fixture.output.appendingPathComponent("release-pair.sha256"),
            encoding: .utf8
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let result = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: [
                "swift", script.path,
                "--catalog-v1", fixture.output.appendingPathComponent("catalog-v1.json").path,
                "--catalog-v2", fixture.output.appendingPathComponent("catalog-v2.json").path,
                "--signing-seed", fixture.signingSeed.path,
                "--trusted-keys", try trustedKeys(fixture).path,
                "--output", rollbackOutput.path,
                "--catalog-sequence", "2",
                "--repository-revision", String(repeating: "d", count: 40),
                "--released-at", "2026-08-25T21:00:00Z",
                "--source-pair", sourcePair,
            ]
        )

        #expect(result.status == 0, Comment(rawValue: result.error))
        let rollbackCatalog = try Self.loadJSON(rollbackOutput.appendingPathComponent("catalog-v2.json"))
        let rollbackModels = try #require(rollbackCatalog["models"] as? [[String: Any]])
        let rollbackActive = try #require(
            rollbackModels.first { $0["id"] as? String == "siglip2-base-patch16-256" }
        )
        let rollbackRetired = try #require(
            rollbackModels.first { $0["id"] as? String == "retired-model" }
        )
        #expect(rollbackActive["availability"] == nil)
        #expect(rollbackRetired["availability"] as? String == "retired")
        #expect(rollbackActive["releaseSequence"] as? Int == 2)
        #expect(rollbackRetired["releaseSequence"] as? Int == 2)

        let verifier = Self.repositoryRoot.appendingPathComponent("scripts/verify-ml-release-pair.py")
        let verification = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [verifier.path, rollbackOutput.path]
        )
        #expect(verification.status == 0, Comment(rawValue: verification.error))
    }

    // MARK: Modular catalog

    @Test func modularCatalogComesFromTheSameRunAndLeavesTheCurrentPairUntouched() throws {
        let plain = try makeFixture()
        let modular = try makeFixture()
        defer { [plain, modular].forEach { try? FileManager.default.removeItem(at: $0.root) } }
        try Data(contentsOf: plain.signingSeed).write(to: modular.signingSeed, options: .atomic)
        let parts = [
            try makePart(modular, role: "text", withTokenizer: true),
            try makePart(modular, role: "image", withTokenizer: false),
        ]

        let withoutParts = try runRelease(plain)
        let withParts = try runRelease(modular, modularCatalog: true, parts: parts)

        #expect(withoutParts.status == 0, Comment(rawValue: withoutParts.error))
        #expect(withParts.status == 0, Comment(rawValue: withParts.error))
        // The current documents are the same bytes whether or not a modular catalog is generated.
        for name in ["catalog-v1.json", "catalog-v2.json"] {
            #expect(
                try Data(contentsOf: plain.output.appendingPathComponent(name))
                    == Data(contentsOf: modular.output.appendingPathComponent(name)), "\(name) changed")
        }
        let pointer = try Self.loadJSON(modular.output.appendingPathComponent("active-pair.json"))
        let payload = try #require(pointer["payload"] as? [String: Any])
        #expect(payload["schemaVersion"] as? Int == 1)
        #expect((payload["objects"] as? [[String: Any]])?.count == 5)
        #expect(!FileManager.default.fileExists(atPath: plain.output.appendingPathComponent("active-v3.json").path))

        let current = try Self.loadJSON(modular.output.appendingPathComponent("catalog-v2.json"))
        let catalog = try Self.loadJSON(modular.output.appendingPathComponent("catalog-v3.json"))
        #expect(catalog["schemaVersion"] as? Int == 3)
        #expect(catalog["catalogSequence"] as? Int == current["catalogSequence"] as? Int)
        let model = try #require((catalog["models"] as? [[String: Any]])?.first)
        let currentModel = try #require((current["models"] as? [[String: Any]])?.first)
        let modelParts = try #require(model["parts"] as? [[String: Any]])
        #expect(modelParts.compactMap { $0["role"] as? String } == ["full", "image", "text"])
        let full = try #require(modelParts.first { $0["role"] as? String == "full" })
        #expect((full["artifacts"] as? NSArray) == (currentModel["artifacts"] as? NSArray))
        #expect(full["revision"] as? String == currentModel["revision"] as? String)
        let text = try #require(modelParts.first { $0["role"] as? String == "text" })
        #expect((text["revision"] as? String)?.hasPrefix("t1-") == true)

        let modularPointer = try Self.loadJSON(modular.output.appendingPathComponent("active-v3.json"))
        let modularPayload = try #require(modularPointer["payload"] as? [String: Any])
        #expect(modularPayload["schemaVersion"] as? Int == 3)
        #expect(modularPayload["pairID"] as? String == payload["pairID"] as? String)
        #expect(
            (modularPayload["objects"] as? [[String: Any]])?.compactMap { $0["name"] as? String }.sorted()
                == ["catalog-v3.json", "catalog-v3.sig"])

        // Publication order: immutable objects, then active-pair.json, then active-v3.json.
        let publisher = try String(
            contentsOf: modular.output.appendingPathComponent("publish-r2.sh"), encoding: .utf8)
        let pairID = try #require(payload["pairID"] as? String)
        for name in ["catalog-v3.json", "catalog-v3.sig"] {
            #expect(publisher.contains("catalog-history/\(pairID)/\(name)"), "\(name) is not uploaded as history")
        }
        // The provenance lists the parts of a modular run, and does not change for a run without the flag.
        let provenance = try Self.loadJSON(modular.output.appendingPathComponent("provenance-v1.json"))
        let provenanceParts = try #require(
            (provenance["models"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]])
        #expect(provenanceParts.compactMap { $0["role"] as? String } == ["image", "text"])
        let plainProvenance = try Self.loadJSON(plain.output.appendingPathComponent("provenance-v1.json"))
        #expect((plainProvenance["models"] as? [[String: Any]])?.first?["parts"] == nil)
        // The evidence of the parts is part of the release metadata.
        #expect(publisher.contains("model-releases/\(pairID)/part-evidence-v1.json"))
        let evidence = try Self.loadJSON(modular.output.appendingPathComponent("part-evidence-v1.json"))
        let evidenceParts = try #require(evidence["parts"] as? [[String: Any]])
        #expect(evidenceParts.compactMap { $0["role"] as? String } == ["image", "text"])
        #expect(evidenceParts.compactMap { $0["revision"] as? String }.contains(text["revision"] as? String ?? ""))
        #expect((evidenceParts.first?["parity"] as? [String: Any])?["top1Agreement"] as? Double == 0.972)
        #expect((evidence["carried"] as? [Any])?.isEmpty == true)
        let partUpload = try #require(publisher.range(of: "/\((text["revision"] as? String) ?? "")/"))
        let currentActivation = try #require(publisher.range(of: "publish_pointer '"))
        let modularActivation = try #require(publisher.range(of: "publish_modular_pointer '"))
        #expect(partUpload.lowerBound < currentActivation.lowerBound)
        #expect(currentActivation.lowerBound < modularActivation.lowerBound)
        let plainPublisher = try String(
            contentsOf: plain.output.appendingPathComponent("publish-r2.sh"), encoding: .utf8)
        #expect(!plainPublisher.contains("active-v3.json"))

        // The pair verifier accepts the signed release and rejects changes to its catalog or pointer.
        let keys = try trustedKeys(modular).path
        let verifier = Self.repositoryRoot.appendingPathComponent("scripts/verify-ml-release-pair.py")
        let accepted = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: ["python3", verifier.path, modular.output.path, "--require-modular", "--keys", keys])
        #expect(accepted.status == 0, Comment(rawValue: accepted.error))
        let fetched = modular.root.appendingPathComponent("fetched", isDirectory: true)
        try FileManager.default.createDirectory(at: fetched, withIntermediateDirectories: false)
        for name in [
            "release-pair.json", "active-pair.json", "catalog-v1.json", "catalog-v1.sig", "catalog-v2.json",
            "catalog-v2.sig", "catalog-v3.json", "catalog-v3.sig", "active-v3.json",
        ] {
            try FileManager.default.copyItem(
                at: modular.output.appendingPathComponent(name), to: fetched.appendingPathComponent(name))
        }
        let pointerFile = fetched.appendingPathComponent("active-v3.json")
        var changedPointer = modularPointer
        let signature = try #require((changedPointer["signature"] as? String).flatMap { Data(base64Encoded: $0) })
        changedPointer["signature"] = Data(repeating: 0, count: signature.count).base64EncodedString()
        try Self.writeJSON(changedPointer, to: pointerFile)
        let rejectedPointer = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: ["python3", verifier.path, fetched.path, "--require-modular", "--keys", keys])
        #expect(rejectedPointer.status != 0)
        #expect(rejectedPointer.error.contains("Active pointer signature is invalid"))

        let tampered = modular.root.appendingPathComponent("tampered", isDirectory: true)
        try FileManager.default.copyItem(at: modular.output, to: tampered)
        var changed = try Self.loadJSON(tampered.appendingPathComponent("catalog-v3.json"))
        var changedModels = try #require(changed["models"] as? [[String: Any]])
        changedModels[0]["revision"] = "r1-0000000000000000"
        changed["models"] = changedModels
        try Self.writeJSON(changed, to: tampered.appendingPathComponent("catalog-v3.json"))
        let rejected = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: ["python3", verifier.path, tampered.path, "--require-modular", "--keys", keys])
        #expect(rejected.status != 0)

        // The same signing key signs the modular catalog and its pointer.
        let signatureVerifier = Self.repositoryRoot.appendingPathComponent("scripts/verify-ml-catalog-signature.swift")
        let pointerCheck = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: [
                "swift", signatureVerifier.path, "--keys", keys, "--pointer",
                modular.output.appendingPathComponent("active-v3.json").path,
            ])
        #expect(pointerCheck.status == 0, Comment(rawValue: pointerCheck.error))
        let catalogCheck = try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: [
                "swift", signatureVerifier.path, "--keys", keys,
                modular.output.appendingPathComponent("catalog-v3.json").path,
                modular.output.appendingPathComponent("catalog-v3.sig").path,
            ])
        #expect(catalogCheck.status == 0, Comment(rawValue: catalogCheck.error))
    }

    @Test func aPartNeedsVectorParityEvidenceAndTheLayoutOfItsRole() throws {
        for (mutation, expected) in [
            (PartMutation.fewQueries, "vector parity evidence failed"),
            (.fewLanguageGroups, "vector parity evidence failed"),
            (.lowCosine, "vector parity evidence failed"),
            (.lowTop1, "vector parity evidence failed"),
            (.lowOverlap, "vector parity evidence failed"),
            (.lowWorstGroup, "vector parity evidence failed"),
            // The measured per-channel int8 numbers of the large text model: refused.
            (.perChannelInt8, "vector parity evidence failed"),
            (.unnamedClass, "vector parity evidence failed"),
            (.valuesAboveOne, "vector parity evidence failed"),
            (.worstAboveMean, "vector parity evidence failed"),
            (.conversionSourceMutableCommit, "vector parity evidence failed"),
            (.conversionSourceOtherCommit, "vector parity evidence failed"),
            (.conversionSourceMalformed, "vector parity evidence failed"),
            (.conversionSourceOtherArtifactRevision, "Artifact manifest revision mismatch"),
            // The recipe names the class of the model; a manifest of another class is refused.
            (.classMismatchSmall, "vector parity evidence failed"),
            (.otherSource, "vector parity evidence failed"),
            (.otherRole, "vector parity evidence failed"),
            (.otherModel, "vector parity evidence failed"),
            (.otherManifestRevision, "Artifact manifest revision mismatch"),
            (.mutableCorpus, "vector parity evidence failed"),
            (.imageWithTokenizer, "Runtime artifact layout failed"),
            (.textWithoutTokenizer, "Runtime artifact layout failed"),
            (.changedFile, "Artifact manifest hash/size mismatch"),
        ] {
            let fixture = try makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let role = mutation == .imageWithTokenizer ? "image" : "text"
            let part = try makePart(
                fixture, role: role, withTokenizer: role == "text" || mutation == .imageWithTokenizer,
                mutation: mutation)

            let result = try runRelease(fixture, modularCatalog: true, parts: [part])

            #expect(result.status != 0, "\(mutation) was accepted")
            #expect(result.error.contains(expected), "\(mutation): \(result.error)")
            #expect(
                !FileManager.default.fileExists(atPath: fixture.output.appendingPathComponent("active-v3.json").path))
        }
    }

    /// A compatibility file whose recipes all name the given model class.
    private func compatibilityFile(in fixture: Fixture, modelClass: String) throws -> URL {
        var file = try Self.loadJSON(
            Self.repositoryRoot.appendingPathComponent("Tools/MLModels/catalog-compatibility.json"))
        var recipes = try #require(file["recipes"] as? [[String: Any]])
        for index in recipes.indices { recipes[index]["modelClass"] = modelClass }
        file["recipes"] = recipes
        let url = fixture.root.appendingPathComponent("catalog-compatibility-\(modelClass).json")
        try Self.writeJSON(file, to: url)
        return url
    }

    @Test func aPartMayNameItsOwnConversionSourceAndModelClass() throws {
        // The measured block-64 numbers of the large text model are the default of the fixture and are accepted by
        // the run of the first test above. These variants are accepted, too, and each of them gives another revision
        // than the default: the revision names the files, the source and every measured number.
        let small: Set<PartMutation> = [.smallModelClass, .smallClassSameNumbers]
        var revisions: [PartMutation: String] = [:]
        for mutation in [
            PartMutation.none, .none, .conversionSource, .conversionSourceOtherRepository, .smallModelClass,
            .smallClassSameNumbers, .otherParityEvidence, .otherCorpus, .otherLanguageGroups, .otherCosine, .otherTop1,
            .otherOverlap, .otherWorstGroup,
        ] {
            let fixture = try makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            // A recipe of the small class takes a manifest of the small class.
            let compatibility = small.contains(mutation) ? try compatibilityFile(in: fixture, modelClass: "small") : nil
            let part = try makePart(fixture, role: "text", withTokenizer: true, mutation: mutation)

            let result = try runRelease(fixture, compatibility: compatibility, modularCatalog: true, parts: [part])

            #expect(result.status == 0, "\(mutation): \(result.error)")
            let evidence = try Self.loadJSON(fixture.output.appendingPathComponent("part-evidence-v1.json"))
            let recorded = try #require((evidence["parts"] as? [[String: Any]])?.first)
            #expect(
                (recorded["conversionSource"] as? String != nil)
                    == [PartMutation.conversionSource, .conversionSourceOtherRepository].contains(mutation))
            #expect(
                (recorded["parity"] as? [String: Any])?["modelClass"] as? String
                    == (small.contains(mutation) ? "small" : "large"))
            let revision = try #require(recorded["revision"] as? String)
            if let earlier = revisions[mutation] {
                #expect(earlier == revision, "the revision of the same part changed")
            }
            revisions[mutation] = revision
        }
        let first = try #require(revisions[.none])
        for (mutation, revision) in revisions where mutation != .none {
            #expect(revision != first, "\(mutation) gave the revision of the default part")
        }
        // The same commit from another repository is another conversion.
        #expect(revisions[.conversionSourceOtherRepository] != revisions[.conversionSource])
    }

    @Test func aPartNeedsACapabilityOfItsRecipe() throws {
        for (capabilities, role) in [(["imageEmbedding"], "text"), (["textEmbedding"], "image")] {
            let fixture = try makeFixture(capabilities: capabilities)
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            var file = try Self.loadJSON(
                Self.repositoryRoot.appendingPathComponent("Tools/MLModels/catalog-compatibility.json"))
            var recipes = try #require(file["recipes"] as? [[String: Any]])
            for index in recipes.indices { recipes[index]["capabilities"] = capabilities }
            file["recipes"] = recipes
            let compatibility = fixture.root.appendingPathComponent("catalog-compatibility.json")
            try Self.writeJSON(file, to: compatibility)
            let part = try makePart(fixture, role: role, withTokenizer: role == "text")

            let result = try runRelease(fixture, compatibility: compatibility, modularCatalog: true, parts: [part])

            #expect(result.status != 0, "\(role) part was accepted")
            #expect(result.error.contains("needs a capability that the recipe lacks"), Comment(rawValue: result.error))
        }
    }

    @Test func theModelClassComesFromTheRecipe() throws {
        // A recipe that names a class that the tool does not know refuses every release.
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var file = try Self.loadJSON(
            Self.repositoryRoot.appendingPathComponent("Tools/MLModels/catalog-compatibility.json"))
        var recipes = try #require(file["recipes"] as? [[String: Any]])
        for index in recipes.indices { recipes[index]["modelClass"] = "medium" }
        file["recipes"] = recipes
        let compatibility = fixture.root.appendingPathComponent("catalog-compatibility.json")
        try Self.writeJSON(file, to: compatibility)

        let result = try runRelease(fixture, compatibility: compatibility)

        #expect(result.status != 0)
        #expect(result.error.contains("contains an invalid recipe"), Comment(rawValue: result.error))

        // A manifest of the small class with numbers that pass the large thresholds, against a large recipe.
        let large = try makeFixture()
        defer { try? FileManager.default.removeItem(at: large.root) }
        let wrongSmall = try makePart(large, role: "text", withTokenizer: true, mutation: .classMismatchSmall)
        let refusedSmall = try runRelease(large, modularCatalog: true, parts: [wrongSmall])
        #expect(refusedSmall.status != 0)
        #expect(refusedSmall.error.contains("vector parity evidence failed"), Comment(rawValue: refusedSmall.error))

        // A manifest of the large class, against a small recipe: its numbers pass the small thresholds, too.
        let small = try makeFixture()
        defer { try? FileManager.default.removeItem(at: small.root) }
        let wrongLarge = try makePart(small, role: "text", withTokenizer: true)
        let refusedLarge = try runRelease(
            small, compatibility: try compatibilityFile(in: small, modelClass: "small"), modularCatalog: true,
            parts: [wrongLarge])
        #expect(refusedLarge.status != 0)
        #expect(refusedLarge.error.contains("vector parity evidence failed"), Comment(rawValue: refusedLarge.error))
    }

    @Test func aPartOptionNeedsTheModularFlag() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let part = try makePart(fixture, role: "text", withTokenizer: true)

        let result = try runRelease(fixture, parts: [part])

        #expect(result.status != 0)
        #expect(result.error.contains("--part needs --modular-catalog"))

        let twice = try runRelease(fixture, modularCatalog: true, parts: [part, part])
        #expect(twice.status != 0)
        #expect(twice.error.contains("must be unique"), Comment(rawValue: twice.error))

        let elsewhere = try runRelease(fixture, includeModel: false, modularCatalog: true, parts: [part])
        #expect(elsewhere.status != 0)
        #expect(elsewhere.error.contains("belong to a --model of this run"), Comment(rawValue: elsewhere.error))
    }

    @Test func theNextModularReleaseKeepsThePartsOfAnUnchangedModelAndDropsThemWhenItChanges() throws {
        let first = try makeFixture(modelPayload: "compiled-model-v1")
        let unchanged = try makeFixture(modelPayload: "compiled-model-v1")
        let changed = try makeFixture(descriptorVersion: 2, modelPayload: "compiled-model-v2")
        defer { [first, unchanged, changed].forEach { try? FileManager.default.removeItem(at: $0.root) } }
        for fixture in [unchanged, changed] {
            try Data(contentsOf: first.signingSeed).write(to: fixture.signingSeed, options: .atomic)
        }
        let parts = [
            try makePart(first, role: "text", withTokenizer: true),
            try makePart(first, role: "image", withTokenizer: false),
        ]
        let release = try runRelease(first, modularCatalog: true, parts: parts)
        #expect(release.status == 0, Comment(rawValue: release.error))

        let same = try runRelease(
            unchanged, sequence: 2, previousOutput: first.output, allowUnchangedCandidate: true, modularCatalog: true,
            previousModular: true)
        let update = try runRelease(
            changed, sequence: 2, previousOutput: first.output, modularCatalog: true, previousModular: true)

        #expect(same.status == 0, Comment(rawValue: same.error))
        #expect(update.status == 0, Comment(rawValue: update.error))
        func pairID(_ fixture: Fixture) throws -> String {
            let pointer = try Self.loadJSON(fixture.output.appendingPathComponent("active-pair.json"))
            return try #require((pointer["payload"] as? [String: Any])?["pairID"] as? String)
        }
        func roles(_ fixture: Fixture) throws -> [String] {
            let catalog = try Self.loadJSON(fixture.output.appendingPathComponent("catalog-v3.json"))
            let model = try #require((catalog["models"] as? [[String: Any]])?.first)
            return ((model["parts"] as? [[String: Any]]) ?? []).compactMap { $0["role"] as? String }
        }
        #expect(try roles(first) == ["full", "image", "text"])
        // A carried part must still be in the bucket before anything mutable is written.
        func publisher(_ fixture: Fixture) throws -> String {
            try String(contentsOf: fixture.output.appendingPathComponent("publish-r2.sh"), encoding: .utf8)
        }
        let firstCatalog = try Self.loadJSON(first.output.appendingPathComponent("catalog-v3.json"))
        let firstParts = try #require(
            ((firstCatalog["models"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]]))
        let textRevision = try #require(firstParts.first { $0["role"] as? String == "text" }?["revision"] as? String)
        #expect(!(try publisher(first)).contains("verify_carried_object '"))
        let carriedCheck = try #require(
            try publisher(unchanged).range(of: "verify_carried_object 'models/\(unchanged.modelID)/\(textRevision)/"))
        let firstMutableWrite = try #require(try publisher(unchanged).range(of: "publish_catalog_mirror '"))
        #expect(carriedCheck.lowerBound < firstMutableWrite.lowerBound)
        let evidenceFileData = try Data(
            contentsOf: first.output.appendingPathComponent("part-evidence-v1.json"))
        func evidenceCheck(_ fixture: Fixture) throws -> [String] {
            try publisher(fixture).split(separator: "\n").map(String.init).filter {
                $0.hasPrefix("verify_carried_object 'model-releases/")
            }
        }
        // The evidence file of the release that holds the evidence must be in the bucket, too.
        let expectedEvidenceCheck =
            "verify_carried_object 'model-releases/\(try pairID(first))/part-evidence-v1.json' "
            + "'\(Self.sha256(evidenceFileData))' \(evidenceFileData.count)"
        #expect(try evidenceCheck(unchanged) == [expectedEvidenceCheck])
        let carriedEvidence = try Self.loadJSON(unchanged.output.appendingPathComponent("part-evidence-v1.json"))
        #expect(carriedEvidence["previousRelease"] as? String == (try pairID(first)))
        #expect((carriedEvidence["parts"] as? [Any])?.isEmpty == true)
        #expect(
            (carriedEvidence["carried"] as? [[String: Any]])?.compactMap { $0["revision"] as? String }.contains(
                textRevision)
                == true)
        // A carried part names the release whose evidence file holds its evidence, also after two releases.
        let firstEvidence = try Self.loadJSON(first.output.appendingPathComponent("part-evidence-v1.json"))
        #expect(firstEvidence["release"] as? String == (try pairID(first)))
        #expect(
            (carriedEvidence["carried"] as? [[String: Any]])?.first?["evidenceRelease"] as? String
                == (try pairID(first)))
        let third = try makeFixture(modelPayload: "compiled-model-v1")
        defer { try? FileManager.default.removeItem(at: third.root) }
        try Data(contentsOf: first.signingSeed).write(to: third.signingSeed, options: .atomic)
        let thirdRelease = try runRelease(
            third, sequence: 3, previousOutput: unchanged.output, allowUnchangedCandidate: true, modularCatalog: true,
            previousModular: true)
        #expect(thirdRelease.status == 0, Comment(rawValue: thirdRelease.error))
        let thirdEvidence = try Self.loadJSON(third.output.appendingPathComponent("part-evidence-v1.json"))
        #expect(
            (thirdEvidence["carried"] as? [[String: Any]])?.first?["evidenceRelease"] as? String
                == (try pairID(first)))
        #expect(thirdEvidence["previousRelease"] as? String == (try pairID(unchanged)))
        // The chain keeps the hash of the first evidence file, and the script checks that file once.
        #expect(try evidenceCheck(third) == [expectedEvidenceCheck])
        // Without the evidence of the previous release a carried part is refused.
        let noEvidence = try makeFixture(modelPayload: "compiled-model-v1")
        defer { try? FileManager.default.removeItem(at: noEvidence.root) }
        try Data(contentsOf: first.signingSeed).write(to: noEvidence.signingSeed, options: .atomic)
        let refused = try runRelease(
            noEvidence, sequence: 2, previousOutput: first.output, allowUnchangedCandidate: true,
            modularCatalog: true, previousModular: true, previousEvidence: false)
        #expect(refused.status != 0)
        #expect(refused.error.contains("no recorded evidence"), Comment(rawValue: refused.error))
        // A refusal comes before anything modular is signed or written.
        for name in ["catalog-v3.json", "catalog-v3.sig", "active-v3.json", "part-evidence-v1.json"] {
            #expect(
                !FileManager.default.fileExists(atPath: noEvidence.output.appendingPathComponent(name).path),
                "\(name) was written by a refused run")
        }
        // The evidence file and the pointer must belong to the previous catalog.
        let otherEvidenceFixture = try makeFixture(modelPayload: "compiled-model-v1")
        defer { try? FileManager.default.removeItem(at: otherEvidenceFixture.root) }
        try Data(contentsOf: first.signingSeed).write(to: otherEvidenceFixture.signingSeed, options: .atomic)
        let otherEvidence = try runRelease(
            otherEvidenceFixture, sequence: 2, previousOutput: first.output, allowUnchangedCandidate: true,
            modularCatalog: true, previousModular: true,
            evidenceFile: unchanged.output.appendingPathComponent("part-evidence-v1.json"))
        #expect(otherEvidence.status != 0)
        #expect(
            otherEvidence.error.contains("evidence belongs to another release"),
            Comment(rawValue: otherEvidence.error))
        let otherPointerFixture = try makeFixture(modelPayload: "compiled-model-v1")
        defer { try? FileManager.default.removeItem(at: otherPointerFixture.root) }
        try Data(contentsOf: first.signingSeed).write(to: otherPointerFixture.signingSeed, options: .atomic)
        let otherPointer = try runRelease(
            otherPointerFixture, sequence: 2, previousOutput: first.output, allowUnchangedCandidate: true,
            modularCatalog: true, previousModular: true,
            pointerFile: unchanged.output.appendingPathComponent("active-v3.json"))
        #expect(otherPointer.status != 0)
        #expect(
            otherPointer.error.contains("pointer does not match the previous modular catalog"),
            Comment(rawValue: otherPointer.error))
        #expect(try roles(unchanged) == ["full", "image", "text"])
        #expect(try roles(changed) == ["full"])

        // A part that this run supplies replaces the carried part of its role.
        let refreshed = try makeFixture(modelPayload: "compiled-model-v1")
        defer { try? FileManager.default.removeItem(at: refreshed.root) }
        try Data(contentsOf: first.signingSeed).write(to: refreshed.signingSeed, options: .atomic)
        let again = try runRelease(
            refreshed, sequence: 2, previousOutput: first.output, allowUnchangedCandidate: true,
            modularCatalog: true, parts: [try makePart(refreshed, role: "text", withTokenizer: true)],
            previousModular: true)
        #expect(again.status == 0, Comment(rawValue: again.error))
        // The supplied text part replaces the carried one; the carried image part is still checked.
        #expect(
            !(try publisher(refreshed)).contains("verify_carried_object 'models/\(refreshed.modelID)/\(textRevision)/"))
        #expect((try publisher(refreshed)).contains("verify_carried_object 'models/\(refreshed.modelID)/i1-"))

        let bare = try makeFixture(modelPayload: "compiled-model-v1")
        defer { try? FileManager.default.removeItem(at: bare.root) }
        try Data(contentsOf: first.signingSeed).write(to: bare.signingSeed, options: .atomic)
        let withoutFlag = try runRelease(
            bare, sequence: 2, previousOutput: first.output, allowUnchangedCandidate: true, previousModular: true)
        #expect(withoutFlag.status != 0)
        #expect(
            withoutFlag.error.contains("--previous-catalog-v3 needs --modular-catalog"),
            Comment(rawValue: withoutFlag.error))
        let evidenceAlone = try runRelease(
            bare, sequence: 2, previousOutput: first.output, allowUnchangedCandidate: true, modularCatalog: true,
            extraArguments: [
                "--previous-part-evidence", first.output.appendingPathComponent("part-evidence-v1.json").path,
            ])
        #expect(evidenceAlone.status != 0)
        #expect(
            evidenceAlone.error.contains("--previous-part-evidence needs --previous-catalog-v3"),
            Comment(rawValue: evidenceAlone.error))
        // The previous catalog and its pointer belong together.
        for arguments in [
            [
                "--previous-catalog-v3", first.output.appendingPathComponent("catalog-v3.json").path,
                "--previous-signature-v3", first.output.appendingPathComponent("catalog-v3.sig").path,
            ],
            ["--previous-pointer-v3", first.output.appendingPathComponent("active-v3.json").path],
        ] {
            let unpaired = try runRelease(
                bare, sequence: 2, previousOutput: first.output, allowUnchangedCandidate: true,
                modularCatalog: true, extraArguments: arguments)
            #expect(unpaired.status != 0)
            #expect(unpaired.error.contains("belong together"), Comment(rawValue: unpaired.error))
        }
        let withoutCurrent = try runRelease(
            bare, sequence: 2, previousOutput: first.output,
            previousV1Only: (
                first.output.appendingPathComponent("catalog-v1.json"),
                first.output.appendingPathComponent("catalog-v1.sig")
            ), modularCatalog: true, previousModular: true)
        #expect(withoutCurrent.status != 0)
        #expect(
            withoutCurrent.error.contains("needs the previous V2 catalog"), Comment(rawValue: withoutCurrent.error))
        #expect(try roles(refreshed) == ["full", "image", "text"])
        let refreshedCatalog = try Self.loadJSON(refreshed.output.appendingPathComponent("catalog-v3.json"))
        #expect(refreshedCatalog["catalogSequence"] as? Int == 2)
    }

    @Test func aPartThatAPreviousModularCatalogCarriesIsCheckedAgain() throws {
        let first = try makeFixture()
        defer { try? FileManager.default.removeItem(at: first.root) }
        let part = try makePart(first, role: "text", withTokenizer: true)
        let release = try runRelease(first, modularCatalog: true, parts: [part])
        #expect(release.status == 0, Comment(rawValue: release.error))
        let key = try MLDSA87.PrivateKey(seedRepresentation: Data(contentsOf: first.signingSeed), publicKey: nil)

        // Each previous catalog is signed by the same key, so only the checks of the tool can refuse it.
        func editParts(_ change: @escaping (inout [[String: Any]]) -> Void) -> (inout [String: Any]) -> Void {
            { catalog in
                var models = catalog["models"] as? [[String: Any]] ?? []
                var parts = models[0]["parts"] as? [[String: Any]] ?? []
                change(&parts)
                models[0]["parts"] = parts
                catalog["models"] = models
            }
        }
        let forgeries: [(name: String, expected: String, change: (inout [String: Any]) -> Void)] = [
            (
                "other host", "artifact metadata is invalid",
                editParts { parts in
                    var artifacts = parts[1]["artifacts"] as? [[String: Any]] ?? []
                    artifacts[0]["url"] = "https://example.test/models/x"
                    parts[1]["artifacts"] = artifacts
                }
            ),
            ("unknown role", "roles are invalid", editParts { parts in parts[1]["role"] = "futurePart" }),
            ("repeated role", "roles are invalid", editParts { parts in parts.append(parts[1]) }),
            (
                "repeated revision", "revisions repeat",
                editParts { parts in
                    var image = parts[1]
                    image["role"] = "image"
                    parts.append(image)
                }
            ),
            (
                "part of the model revision", "revision is invalid",
                editParts { parts in parts[1]["revision"] = parts[0]["revision"] }
            ),
            ("catalog of another release", "not the one of the previous release", { $0["catalogSequence"] = 7 }),
            (
                "pointer with a wrong signature", "pointer does not match the previous modular catalog", { _ in }
            ),
            (
                "pointer of the current schema", "pointer does not match the previous modular catalog",
                { _ in }
            ),
            (
                "duplicate model", "duplicate model IDs",
                { catalog in
                    let models = catalog["models"] as? [[String: Any]] ?? []
                    catalog["models"] = models + models
                }
            ),
        ]
        for forgery in forgeries {
            let next = try makeFixture()
            defer { try? FileManager.default.removeItem(at: next.root) }
            try Data(contentsOf: first.signingSeed).write(to: next.signingSeed, options: .atomic)
            let forged = first.root.appendingPathComponent(
                "forged-\(forgery.name.replacingOccurrences(of: " ", with: "-"))")
            try FileManager.default.copyItem(at: first.output, to: forged)
            var catalog = try Self.loadJSON(forged.appendingPathComponent("catalog-v3.json"))
            forgery.change(&catalog)
            let catalogURL = forged.appendingPathComponent("catalog-v3.json")
            try Self.writeJSON(catalog, to: catalogURL)
            try Self.writeJSON(
                [
                    "algorithm": "ml-dsa-87",
                    "signature": try key.signature(for: Data(contentsOf: catalogURL)).base64EncodedString(),
                ],
                to: forged.appendingPathComponent("catalog-v3.sig"))

            // The previous pointer is signed for the forged catalog, so that only the checks of the tool can refuse it.
            var pointer = try Self.loadJSON(forged.appendingPathComponent("active-v3.json"))
            var payload = try #require(pointer["payload"] as? [String: Any])
            var objects = try #require(payload["objects"] as? [[String: Any]])
            for index in objects.indices {
                let name = try #require(objects[index]["name"] as? String)
                let data = try Data(contentsOf: forged.appendingPathComponent(name))
                objects[index]["sha256"] = Self.sha256(data)
                objects[index]["bytes"] = data.count
            }
            payload["objects"] = objects
            if forgery.name == "pointer of the current schema" { payload["schemaVersion"] = 1 }
            pointer["payload"] = payload
            let signedPayload = try JSONSerialization.data(
                withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
            pointer["signature"] = try key.signature(for: signedPayload).base64EncodedString()
            if forgery.name == "pointer with a wrong signature" {
                pointer["signature"] = Data(repeating: 0, count: 4627).base64EncodedString()
            }
            try Self.writeJSON(pointer, to: forged.appendingPathComponent("active-v3.json"))

            let result = try runRelease(
                next, sequence: 2, previousOutput: forged, allowUnchangedCandidate: true, modularCatalog: true,
                previousModular: true, previousEvidence: false)

            #expect(result.status != 0, "\(forgery.name) was accepted")
            #expect(result.error.contains(forgery.expected), "\(forgery.name): \(result.error)")
        }
    }

    private enum PartMutation {
        case none, fewQueries, fewLanguageGroups, lowCosine, lowTop1, lowOverlap, lowWorstGroup, perChannelInt8
        case otherSource, otherRole, otherModel, unnamedClass, smallModelClass
        case imageWithTokenizer, textWithoutTokenizer, changedFile, otherManifestRevision, mutableCorpus
        case conversionSource, conversionSourceOtherCommit, conversionSourceMalformed
        case conversionSourceOtherArtifactRevision, conversionSourceMutableCommit, valuesAboveOne, worstAboveMean
        case otherParityEvidence, conversionSourceOtherRepository, classMismatchSmall
        case otherCorpus, otherLanguageGroups, otherCosine, otherTop1, otherOverlap, otherWorstGroup
        case smallClassSameNumbers
    }

    /// A part directory: the converted files, the artifact manifest of the converter and the part manifest with its
    /// measured agreement of vectors. Its source is the pinned revision that the model fixture uses.
    private func makePart(
        _ fixture: Fixture, role: String, withTokenizer: Bool, mutation: PartMutation = .none
    ) throws -> (role: String, directory: URL) {
        let directory = fixture.root.appendingPathComponent("part-\(role)", isDirectory: true)
        let root = directory.appendingPathComponent(
            role == "text" ? "Text.mlmodelc" : "Image.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let weights = Data("\(role)-weights".utf8)
        try weights.write(to: root.appendingPathComponent("weights.bin"))
        let releaseSource = "3f9f96cb90da5dbc758b01813f2f6f1aee24c1ab"
        let ownCommit = String(repeating: "d", count: 40)
        let ownSource = [
            PartMutation.conversionSource, .conversionSourceOtherArtifactRevision, .conversionSourceOtherRepository,
        ]
        .contains(mutation)
        // A conversion source with a mutable name ("main") must fail on its own, not behind another check.
        let sourceRevision =
            ownSource ? ownCommit : (mutation == .conversionSourceMutableCommit ? "main" : releaseSource)
        var rows = [(root.lastPathComponent + "/weights.bin", Self.sha256(weights), weights.count)]
        if withTokenizer && mutation != .textWithoutTokenizer {
            let tokenizer = Data("tokenizer".utf8)
            try tokenizer.write(to: directory.appendingPathComponent("tokenizer.json"))
            rows.append(("tokenizer.json", Self.sha256(tokenizer), tokenizer.count))
        }
        if mutation == .changedFile { rows[0].1 = String(repeating: "0", count: 64) }
        let artifactRevision =
            mutation == .otherManifestRevision || mutation == .conversionSourceOtherArtifactRevision
            ? String(repeating: "f", count: 40) : sourceRevision
        try Self.writeJSON(
            [
                "schema_version": 1,
                "revision": artifactRevision,
                "tools": ["coremltools": "9.0"],
                "files": rows.map { ["path": $0.0, "sha256": $0.1, "bytes": $0.2] },
            ] as [String: Any], to: directory.appendingPathComponent("artifact-manifest.json"))
        // The default numbers are the measured ones of the large text model with int8 per block of 64.
        var parity: [String: Any] = [
            "queryCorpusRevision": mutation == .mutableCorpus
                ? "main" : String(repeating: mutation == .otherCorpus ? "a" : "e", count: 40),
            "modelClass": mutation == .unnamedClass
                ? "medium"
                : ([.smallModelClass, .classMismatchSmall, .smallClassSameNumbers].contains(mutation)
                    ? "small" : "large"),
            "queryCount": mutation == .fewQueries
                ? 149 : (mutation == .smallModelClass ? 50 : (mutation == .otherParityEvidence ? 546 : 545)),
            "languageGroups": mutation == .fewLanguageGroups
                ? 11 : (mutation == .smallModelClass ? 1 : (mutation == .otherLanguageGroups ? 18 : 17)),
            "minimumCosine": mutation == .lowCosine ? 0.98 : (mutation == .otherCosine ? 0.9995 : 0.999),
            "top1Agreement": mutation == .lowTop1 ? 0.94 : (mutation == .otherTop1 ? 0.973 : 0.972),
            "meanTop10Overlap": mutation == .lowOverlap ? 0.96 : (mutation == .otherOverlap ? 0.976 : 0.975),
            "worstGroupTop10Overlap": mutation == .lowWorstGroup
                ? 0.92 : (mutation == .otherWorstGroup ? 0.958 : 0.957),
        ]
        if mutation == .valuesAboveOne { parity["minimumCosine"] = 1.3 }
        if mutation == .worstAboveMean { parity["worstGroupTop10Overlap"] = 0.99 }
        if mutation == .perChannelInt8 {
            parity["minimumCosine"] = 0.9948
            parity["top1Agreement"] = 0.949
            parity["meanTop10Overlap"] = 0.957
            parity["worstGroupTop10Overlap"] = 0.920
        }
        var manifest: [String: Any] = [
            "schemaVersion": 1, "modelID": mutation == .otherModel ? "another-model" : fixture.modelID,
            "role": mutation == .otherRole ? (role == "text" ? "image" : "text") : role,
            "sourceRevision": mutation == .otherSource ? String(repeating: "9", count: 40) : sourceRevision,
            "parity": parity,
        ]
        switch mutation {
        case .conversionSource, .conversionSourceOtherArtifactRevision:
            manifest["conversionSource"] = "example-org/example-model@\(ownCommit)"
        case .conversionSourceOtherRepository:
            manifest["conversionSource"] = "example-org/other-model@\(ownCommit)"
        case .conversionSourceOtherCommit:
            // The source revision stays the one of the release manifest.
            manifest["conversionSource"] = "example-org/example-model@\(ownCommit)"
        case .conversionSourceMalformed:
            manifest["conversionSource"] = "not a source"
        case .conversionSourceMutableCommit:
            manifest["conversionSource"] = "example-org/example-model@main"
        default: break
        }
        try Self.writeJSON(manifest, to: directory.appendingPathComponent("part-manifest.json"))
        return (role, directory)
    }

    private struct Fixture {
        let root: URL
        let model: URL
        let evidence: URL
        let qualification: URL
        let notices: URL
        let output: URL
        let signingSeed: URL
        let modelID: String
    }

    private func makeFixture(
        manifestHash: String? = nil,
        runtimeIOSPhysical: Bool = true,
        duplicateManifestPath: Bool = false,
        descriptorVersion: Int = 1,
        modelPackageExtension: String = "mlmodelc",
        modelPayload: String = "compiled-model",
        modelID: String = "siglip2-base-patch16-256",
        compatibilityKey: String = "siglip-dual-encoder-v1",
        capabilities: [String] = ["imageEmbedding", "textEmbedding"],
        face: Bool = false
    ) throws -> Fixture {
        var releaseManifest: [String: Any] = [
            "schemaVersion": 1,
            "modelID": modelID,
            "compatibilityKey": compatibilityKey,
            "sourceRevision": "3f9f96cb90da5dbc758b01813f2f6f1aee24c1ab",
            "descriptorVersion": descriptorVersion,
            "embeddingDimension": 768,
            "role": "dualEncoder",
            "capabilities": capabilities,
            "licenseIdentifier": "Apache-2.0",
        ]
        if face {
            let url = Self.repositoryRoot.appendingPathComponent("Tools/MLModels/SFace/release-manifest.json")
            releaseManifest = try Self.loadJSON(url)
        }
        let modelID = try #require(releaseManifest["modelID"] as? String)
        let sourceRevision = try #require(releaseManifest["sourceRevision"] as? String)
        let capabilities = try #require(releaseManifest["capabilities"] as? [String])
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-release-tests-\(UUID().uuidString)", isDirectory: true)
        let model = root.appendingPathComponent("model", isDirectory: true)
        let modelRootName = face ? "SFace.mlmodelc" : "SigLIP2.\(modelPackageExtension)"
        let compiled = model.appendingPathComponent(modelRootName, isDirectory: true)
        let evidence = root.appendingPathComponent("evidence", isDirectory: true)
        let qualification = root.appendingPathComponent("qualification", isDirectory: true)
        let notices = root.appendingPathComponent("notices", isDirectory: true)
        let output = root.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: qualification, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: notices, withIntermediateDirectories: true)

        let notice = Data("Apache-2.0 test notice".utf8)
        let files = [
            ("\(modelRootName)/weights.bin", Data(modelPayload.utf8)),
            face ? ("LICENSE.txt", notice) : ("tokenizer.json", Data("tokenizer".utf8)),
        ]
        let rows = try files.sorted { $0.0 < $1.0 }.map { path, data in
            try data.write(to: model.appendingPathComponent(path))
            return (path, Self.sha256(data), data.count)
        }
        let fields = [
            "modelID", "compatibilityKey", "sourceRevision", "descriptorVersion", "embeddingDimension", "role",
        ]
        let header = try fields.map { field in "\(field):\(try #require(releaseManifest[field]))" }
        let fingerprint =
            (header + [
                "capabilities:\(capabilities.sorted().joined(separator: ","))",
                "licenseIdentifier:Apache-2.0",
            ] + rows.map { "\($0.0):\($0.1):\($0.2)" }).joined(separator: "\n")
        let artifactRevision =
            "r1-"
            + SHA256.hash(data: Data(fingerprint.utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        var manifestFiles: [[String: Any]] = [
            ["path": rows[0].0, "bytes": rows[0].2, "sha256": manifestHash ?? rows[0].1],
            ["path": rows[1].0, "bytes": rows[1].2, "sha256": rows[1].1],
        ]
        if duplicateManifestPath { manifestFiles.append(manifestFiles[0]) }
        let manifest: [String: Any] = [
            "schema_version": 1,
            "revision": sourceRevision,
            "tools": ["coremltools": "9.0"],
            "files": manifestFiles,
        ]
        try Self.writeJSON(manifest, to: model.appendingPathComponent("artifact-manifest.json"))
        try Self.writeJSON(releaseManifest, to: model.appendingPathComponent("release-manifest.json"))

        var gates = [
            "sourceCoreMLNumerics": true,
            "licenseAndProvenance": true,
            "artifactSizeAndDisk": true,
            "runtimeMacOS": true,
            "runtimeIOSPhysical": runtimeIOSPhysical,
        ]
        if face {
            gates["faceQuality"] = true
        } else {
            gates["tokenizerCompatibility"] = true
            gates["searchQuality"] = true
            gates["modelTokenizerPair"] = true
        }
        var report: [String: Any] = [
            "schemaVersion": 1,
            "modelID": modelID,
            "sourceRevision": sourceRevision,
            "artifactRevision": artifactRevision,
            "converterRevision": String(repeating: "a", count: 40),
            "qualificationCorpusRevision": String(repeating: "b", count: 40),
            "xcodeBuild": "17F113",
            "coremltoolsVersion": "9.0",
            "hardwareModel": "iPhone-test",
            "osVersion": "26.0",
            "peakResidentBytes": 100_000_000,
            "imageP95Milliseconds": 10.0,
            "reachedSeriousThermalState": false,
            "neuralEngineExecutionVerified": true,
            "gates": gates,
        ]
        if !face { report["textP95Milliseconds"] = 5.0 }
        try Self.writeJSON(
            report,
            to: qualification.appendingPathComponent("\(modelID).json")
        )
        let noticeURL = notices.appendingPathComponent("\(modelID).txt")
        try notice.write(to: noticeURL)
        let releaseEvidence: [String: Any] = [
            "schemaVersion": 1,
            "modelID": modelID,
            "sourceRevision": sourceRevision,
            "sourceURL": "https://example.test/models/\(modelID)",
            "licenseIdentifier": "Apache-2.0",
            "licenseURL": "https://example.test/licenses/apache-2.0",
            "noticeSHA256": Self.sha256(notice),
            "rights": [
                "productUse": true,
                "commercialUse": true,
                "modification": true,
                "formatConversion": true,
                "redistribution": true,
                "appStoreDistribution": true,
            ],
        ]
        try Self.writeJSON(
            releaseEvidence,
            to: evidence.appendingPathComponent("\(modelID).json")
        )
        // A key that this test creates in memory; the seed file lives only in the test directory.
        let signingSeed = root.appendingPathComponent("catalog-mldsa87.seed")
        try MLDSA87.PrivateKey().seedRepresentation.write(to: signingSeed)
        return Fixture(
            root: root,
            model: model,
            evidence: evidence,
            qualification: qualification,
            notices: notices,
            output: output,
            signingSeed: signingSeed,
            modelID: modelID
        )
    }

    private func runRelease(
        _ fixture: Fixture,
        includeQualification: Bool = true,
        sequence: UInt64 = 1,
        previousOutput: URL? = nil,
        previousV1Only: (catalog: URL, signature: URL)? = nil,
        allowUnchangedCandidate: Bool = false,
        includeModel: Bool = true,
        retiredModelIDs: [String] = [],
        channel: String? = nil,
        allowEmptyV1: Bool = false,
        compatibility: URL? = nil,
        legacyKeys: [[String: Any]] = [],
        signingKeyListed: Bool = true,
        interpreted: Bool = false,
        modularCatalog: Bool = false,
        parts: [(role: String, directory: URL)] = [],
        previousModular: Bool = false,
        previousEvidence: Bool = true,
        evidenceFile: URL? = nil,
        pointerFile: URL? = nil,
        extraArguments: [String] = []
    ) throws -> (status: Int32, output: String, error: String) {
        var arguments = [
            "--signing-seed", fixture.signingSeed.path,
            "--trusted-keys", try trustedKeys(fixture, legacy: legacyKeys, listSigningKey: signingKeyListed).path,
            "--output", fixture.output.path,
            "--bucket", "test-bucket",
            "--base-url", "https://models.oncloud.at/models/",
            "--candidate-root", fixture.root.path,
            "--evidence-dir", fixture.evidence.path,
            "--notices-dir", fixture.notices.path,
            "--repository-revision", String(repeating: "c", count: 40),
            "--released-at", "2026-08-25T20:00:00Z",
            "--catalog-sequence", String(sequence),
        ]
        if includeModel {
            arguments += ["--model", "\(fixture.modelID)=\(fixture.model.path)"]
        }
        if !retiredModelIDs.isEmpty {
            let manifestURL = fixture.root.appendingPathComponent("retired-models.json")
            try Self.writeJSON(
                ["schemaVersion": 1, "modelIDs": retiredModelIDs],
                to: manifestURL
            )
            arguments += ["--retired-models", manifestURL.path]
        }
        if includeQualification {
            arguments += ["--qualification-dir", fixture.qualification.path]
        } else {
            arguments += ["--qualification-dir", fixture.root.appendingPathComponent("missing-qualification").path]
        }
        if let previousV1Only {
            arguments += [
                "--previous-catalog-v1", previousV1Only.catalog.path,
                "--previous-signature-v1", previousV1Only.signature.path,
            ]
        } else if let previousOutput {
            arguments += [
                "--previous-catalog-v1", previousOutput.appendingPathComponent("catalog-v1.json").path,
                "--previous-signature-v1", previousOutput.appendingPathComponent("catalog-v1.sig").path,
                "--previous-catalog-v2", previousOutput.appendingPathComponent("catalog-v2.json").path,
                "--previous-signature-v2", previousOutput.appendingPathComponent("catalog-v2.sig").path,
            ]
        }
        if modularCatalog {
            arguments.append("--modular-catalog")
        }
        for part in parts {
            arguments += ["--part", "\(fixture.modelID):\(part.role)=\(part.directory.path)"]
        }
        if previousModular, let previousOutput {
            arguments += [
                "--previous-catalog-v3", previousOutput.appendingPathComponent("catalog-v3.json").path,
                "--previous-signature-v3", previousOutput.appendingPathComponent("catalog-v3.sig").path,
            ]
            arguments += [
                "--previous-pointer-v3", (pointerFile ?? previousOutput.appendingPathComponent("active-v3.json")).path,
            ]
            if previousEvidence {
                arguments += [
                    "--previous-part-evidence",
                    (evidenceFile ?? previousOutput.appendingPathComponent("part-evidence-v1.json")).path,
                ]
            }
        }
        arguments += extraArguments
        if allowUnchangedCandidate {
            arguments.append("--allow-unchanged-candidate")
        }
        if allowEmptyV1 {
            arguments.append("--allow-empty-v1")
        }
        if let channel {
            arguments += ["--channel", channel]
        }
        if let compatibility {
            arguments += ["--compatibility", compatibility.path]
        }
        guard interpreted else {
            guard let binary = CompiledReleaseScript.binary else {
                throw CompiledReleaseScript.Failure(description: "the suite did not compile the release script")
            }
            return try Self.run(executable: binary, arguments: arguments)
        }
        return try Self.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["swift", CompiledReleaseScript.source.path] + arguments
        )
    }

    /// A key list with `legacy` entries and, unless `listSigningKey` is false, the fixture's signing key.
    private func trustedKeys(
        _ fixture: Fixture, legacy: [[String: Any]] = [], listSigningKey: Bool = true
    ) throws -> URL {
        let key = try MLDSA87.PrivateKey(seedRepresentation: Data(contentsOf: fixture.signingSeed), publicKey: nil)
        let url = fixture.root.appendingPathComponent("ml-catalog-keys-\(UUID().uuidString).json")
        let signing: [String: Any] = [
            "algorithm": "ml-dsa-87", "publicKey": key.publicKey.rawRepresentation.base64EncodedString(),
        ]
        let other: [String: Any] = [
            "algorithm": "ml-dsa-87",
            "publicKey": try MLDSA87.PrivateKey().publicKey.rawRepresentation.base64EncodedString(),
        ]
        try Self.writeJSON(
            ["schemaVersion": 1, "keys": legacy + (listSigningKey ? [signing] : [other])], to: url)
        return url
    }

    private static func run(
        executable: URL,
        arguments: [String]
    ) throws -> (status: Int32, output: String, error: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        )
    }

    fileprivate static var repositoryRoot: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func writeJSON(_ object: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url)
    }

    private static func loadJSON(_ url: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }
}

/// Compiles `prepare-ml-model-release.swift` once for the suite, so each release run starts a binary instead of
/// compiling 1,900 lines again. The binary lives in a temporary directory that the suite removes afterwards.
private struct CompiledReleaseScript: SuiteTrait, TestScoping {
    static let source = MLModelReleaseAutomationTests.repositoryRoot.appendingPathComponent(
        "scripts/prepare-ml-model-release.swift")

    @TaskLocal static var binary: URL?

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MLModelReleaseAutomationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("prepare-ml-model-release")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = ["swiftc", Self.source.path, "-o", binary.path]
        let errors = Pipe()
        compiler.standardError = errors
        try compiler.run()
        let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
        compiler.waitUntilExit()
        guard compiler.terminationStatus == 0 else {
            throw Failure(description: String(decoding: diagnostics, as: UTF8.self))
        }
        try await Self.$binary.withValue(binary, operation: function)
    }
}
