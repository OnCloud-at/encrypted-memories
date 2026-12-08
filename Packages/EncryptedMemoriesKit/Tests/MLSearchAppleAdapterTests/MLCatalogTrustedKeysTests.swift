import CryptoKit
import Foundation
import MLSearchCore
import Testing

@testable import MLSearchAppleAdapter

@Suite(.serialized) struct MLCatalogTrustedKeysTests {
    private final class StubProtocol: CatalogStubProtocol, @unchecked Sendable {}

    /// The SHA-256 of the catalog-v1.json that production serves since July 2026.
    private static let liveLegacyCatalogSHA256 = "9e799b21e61ffc0a5e5feb784523e6cbf0170cd0537a7efaab1dac8cd65531b1"
    private static let legacyPublicKey = "qXMyoYhp7TbPPXPAyEKDoy+kkl8He7I5RNXWgjNc5Kk="

    @Test func productionListLimitsTheLegacyKeyToThePublishedCatalog() throws {
        let legacy = MLCatalogTrustedKeys.production.keys.filter { $0.algorithm == .ed25519 }
        #expect(legacy.count == 1)
        #expect(legacy.first?.publicKey == Data(base64Encoded: Self.legacyPublicKey))
        #expect(legacy.first?.documents == [Self.liveLegacyCatalogSHA256])
    }

    /// Fails until the owner adds the public keys of the active and the reserve ML-DSA-87 key: without them no new
    /// catalog can be accepted.
    @Test func productionListHoldsTheActiveAndTheReserveMLDSA87Key() {
        let keys = MLCatalogTrustedKeys.production.keys.filter { $0.algorithm == .mlDSA87 }
        #expect(Set(keys.map(\.publicKey)).count >= 2)
        #expect(keys.allSatisfy { $0.documents == nil })
    }

    @Test func onlyAListedMLDSAKeyVerifiesADetachedSignature() throws {
        let listed = try MLDSA87.PrivateKey()
        let unlisted = try MLDSA87.PrivateKey()
        let keys = MLCatalogTrustedKeys(keys: [
            .init(algorithm: .mlDSA87, publicKey: listed.publicKey.rawRepresentation, documents: nil)
        ])
        let document = Data("catalog".utf8)

        #expect(keys.isValidDetachedSignature(try detached(listed.signature(for: document)), for: document))
        #expect(!keys.isValidDetachedSignature(try detached(unlisted.signature(for: document)), for: document))
        #expect(!keys.isValidDetachedSignature(try detached(listed.signature(for: document)), for: Data("other".utf8)))
        #expect(
            !keys.isValidDetachedSignature(
                try detached(listed.signature(for: document), algorithm: "ml-dsa-65"), for: document))
    }

    @Test func aKeyWithDocumentsVerifiesOnlyThoseDocuments() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pinned = Data("published catalog".utf8)
        let other = Data("new catalog".utf8)
        let keys = MLCatalogTrustedKeys(keys: [
            .init(
                algorithm: .ed25519, publicKey: key.publicKey.rawRepresentation,
                documents: [SHA256.hash(data: pinned).map { String(format: "%02x", $0) }.joined()])
        ])

        #expect(keys.isValidDetachedSignature(try key.signature(for: pinned), for: pinned))
        #expect(!keys.isValidDetachedSignature(try key.signature(for: other), for: other))
        #expect(
            !keys.isValidDetachedSignature(try detached(key.signature(for: other), algorithm: "ed25519"), for: other))
        #expect(!keys.isValidSignature(try key.signature(for: other), algorithm: .ed25519, for: other))
        // A valid Ed25519 signature labelled with another algorithm verifies nothing.
        #expect(!keys.isValidDetachedSignature(try detached(key.signature(for: pinned)), for: pinned))
    }

    @Test func listSkipsAnUnknownAlgorithmAndRejectsAnInvalidKey() throws {
        let key = try MLDSA87.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        let list = try MLCatalogTrustedKeys(
            listData: listData([
                ["algorithm": "future-algorithm", "publicKey": "AA=="],
                ["algorithm": "ml-dsa-87", "publicKey": key],
            ]))
        #expect(list?.keys.map(\.algorithm) == [.mlDSA87])
        #expect(try MLCatalogTrustedKeys(listData: listData([["algorithm": "ml-dsa-87", "publicKey": "AA=="]])) == nil)
    }

    @Test func providerAcceptsAnMLDSAPairAndKeepsItWhenALaterPairHasNoListedSignature() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trusted-catalog-keys-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pointerURL = URL(string: "https://catalog.test/active-pair.json")!
        let artifactBaseURL = URL(string: "https://catalog.test/models/")!
        let signer = try MLDSA87.PrivateKey()
        let legacy = Curve25519.Signing.PrivateKey()
        let firstV1 = try v1Data(revision: "revision-1", artifactBaseURL: artifactBaseURL)
        let keys = MLCatalogTrustedKeys(keys: [
            .init(
                algorithm: .ed25519, publicKey: legacy.publicKey.rawRepresentation,
                documents: [SHA256.hash(data: firstV1).map { String(format: "%02x", $0) }.joined()]),
            .init(algorithm: .mlDSA87, publicKey: signer.publicKey.rawRepresentation, documents: nil),
        ])
        let provider = SignedRemoteMLModelCatalogProvider(
            trustedCatalog: .builtIn,
            cacheDirectory: root,
            endpoint: try AppleSmartSearchCatalogEndpoint(previewBaseURL: artifactBaseURL),
            session: catalogStubSession(for: StubProtocol.self),
            trustedKeys: keys
        )
        let first = try pair(
            sequence: 1, pointerURL: pointerURL, artifactBaseURL: artifactBaseURL, v1: firstV1,
            sign: { try (self.detached(signer.signature(for: $0)), "ml-dsa-87", signer.signature(for: $0)) })
        StubProtocol.configure(responses: first)
        #expect(
            try await provider.catalog().entry(for: MLModelCatalogEntry.tinyCLIPVit40M.id)?.downloadPlan?.revision
                == "revision-1")

        let unlisted = try MLDSA87.PrivateKey()
        StubProtocol.configure(
            responses: try pair(
                sequence: 2, pointerURL: pointerURL, artifactBaseURL: artifactBaseURL, v1: firstV1,
                sign: { try (self.detached(unlisted.signature(for: $0)), "ml-dsa-87", unlisted.signature(for: $0)) }))
        #expect(
            try await provider.catalog().entry(for: MLModelCatalogEntry.tinyCLIPVit40M.id)?.downloadPlan?.revision
                == "revision-1")

        StubProtocol.configure(
            responses: try pair(
                sequence: 2, pointerURL: pointerURL, artifactBaseURL: artifactBaseURL, v1: firstV1,
                sign: { try (legacy.signature(for: $0), nil, legacy.signature(for: $0)) }))
        #expect(
            try await provider.catalog().entry(for: MLModelCatalogEntry.tinyCLIPVit40M.id)?.downloadPlan?.revision
                == "revision-1")
    }

    @Test func productionFallbackAcceptsOnlyThePinnedLegacyCatalog() async throws {
        let endpoint = AppleSmartSearchCatalogEndpoint.production
        let legacy = Curve25519.Signing.PrivateKey()
        let pinned = try v1Data(revision: "revision-1", artifactBaseURL: endpoint.artifactBaseURL)
        let unpinned = try v1Data(revision: "revision-2", artifactBaseURL: endpoint.artifactBaseURL)
        let keys = MLCatalogTrustedKeys(keys: [
            .init(
                algorithm: .ed25519, publicKey: legacy.publicKey.rawRepresentation,
                documents: [SHA256.hash(data: pinned).map { String(format: "%02x", $0) }.joined()])
        ])
        for (document, expectedRevision) in [(pinned, "revision-1"), (unpinned, nil)] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trusted-catalog-legacy-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            StubProtocol.configure(responses: [
                SignedRemoteMLModelCatalogProvider.catalogURL: document,
                endpoint.catalogRootURL.appendingPathComponent("catalog-v1.sig"): try legacy.signature(for: document),
            ])
            let provider = SignedRemoteMLModelCatalogProvider(
                trustedCatalog: .builtIn,
                cacheDirectory: root.appendingPathComponent("catalog"),
                endpoint: endpoint,
                session: catalogStubSession(for: StubProtocol.self),
                legacyCacheDirectory: root,
                trustedKeys: keys
            )
            let revision = try? await provider.catalog().entry(for: MLModelCatalogEntry.tinyCLIPVit40M.id)?
                .downloadPlan?.revision
            #expect(revision == expectedRevision)
        }
    }

    // MARK: - Fixtures

    private func detached(_ signature: Data, algorithm: String = "ml-dsa-87") throws -> Data {
        try JSONSerialization.data(
            withJSONObject: ["algorithm": algorithm, "signature": signature.base64EncodedString()],
            options: [.sortedKeys])
    }

    private func listData(_ entries: [[String: String]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "keys": entries], options: [.sortedKeys])
    }

    private func v1Data(revision: String, artifactBaseURL: URL) throws -> Data {
        let document = MLRemoteModelCatalogDocument(models: [
            .init(
                id: MLModelCatalogEntry.tinyCLIPVit40M.id,
                revision: revision,
                artifacts: [
                    .init(
                        path: "TinyCLIP.mlmodelc/weights.bin",
                        url: artifactBaseURL.appendingPathComponent("tiny/\(revision)/weights.bin"),
                        sha256: String(repeating: "a", count: 64),
                        bytes: 123
                    )
                ]
            )
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(document)
    }

    /// A content-addressed pair. `sign` returns the detached signature file, the pointer algorithm and the pointer
    /// signature for the bytes it receives.
    private func pair(
        sequence: UInt64,
        pointerURL: URL,
        artifactBaseURL: URL,
        v1: Data,
        sign: (Data) throws -> (detached: Data, algorithm: String?, signature: Data)
    ) throws -> [URL: Data] {
        let id = MLModelCatalogEntry.tinyCLIPVit40M.id
        let v2Document = MLRemoteModelCatalogDocumentV2(
            catalogSequence: sequence,
            models: [
                .init(
                    id: id,
                    compatibilityKey: "clip-dual-encoder-v1",
                    releaseSequence: sequence,
                    revision: "revision-\(sequence)",
                    descriptor: .init(identifier: id.rawValue, version: 1, embeddingDimension: 512),
                    sourceRevision: String(repeating: "b", count: 40),
                    licenseIdentifier: "MIT",
                    role: "dualEncoder",
                    capabilities: ["imageEmbedding", "textEmbedding"],
                    artifacts: [
                        .init(
                            path: "TinyCLIP.mlmodelc/weights.bin",
                            url: artifactBaseURL.appendingPathComponent("tiny/revision-\(sequence)/weights.bin"),
                            sha256: String(repeating: "a", count: 64),
                            bytes: 123
                        )
                    ]
                )
            ]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let v2 = try encoder.encode(v2Document)
        let manifest = Data("release-pair-\(sequence)".utf8)
        let pairID = SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined()
        let values: [(String, Data)] = [
            ("catalog-v1.json", v1), ("catalog-v1.sig", try sign(v1).detached),
            ("catalog-v2.json", v2), ("catalog-v2.sig", try sign(v2).detached),
            ("release-pair.json", manifest),
        ]
        let payload: [String: Any] = [
            "schemaVersion": 1,
            "pairID": pairID,
            "catalogSequence": sequence,
            "objects": values.map { name, data in
                [
                    "name": name, "path": "catalog-history/\(pairID)/\(name)",
                    "sha256": SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                    "bytes": data.count,
                ] as [String: Any]
            },
        ]
        let payloadData = try JSONSerialization.data(
            withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        let signed = try sign(payloadData)
        var pointer: [String: Any] = [
            "payload": payload, "signature": signed.signature.base64EncodedString(),
        ]
        pointer["algorithm"] = signed.algorithm
        var responses = [pointerURL: try JSONSerialization.data(withJSONObject: pointer, options: [.sortedKeys])]
        for (name, data) in values {
            responses[
                pointerURL.deletingLastPathComponent().appendingPathComponent("catalog-history/\(pairID)/\(name)")] =
                data
        }
        return responses
    }
}
