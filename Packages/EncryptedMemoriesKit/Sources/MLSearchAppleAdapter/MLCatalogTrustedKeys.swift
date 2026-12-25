import CryptoKit
import Foundation
import PhotosCore

/// The keys that may sign a kind of file of the project server: a model catalog with its detached signatures and the
/// active pair pointer, or the feature switches. Each kind has its own list, so no key signs both.
///
/// `ml-catalog-keys.json` holds the catalog list once for the app and the release tools. A key of an algorithm that this
/// app does not know is skipped, so a later algorithm needs only a new entry. A key with `documents` verifies only the
/// documents with one of these SHA-256 values: the legacy Ed25519 key signs the published catalog-v1 and nothing new.
struct MLCatalogTrustedKeys: Sendable {
    enum Algorithm: String, Sendable {
        case ed25519
        case mlDSA87 = "ml-dsa-87"
    }

    struct Key: Sendable {
        let algorithm: Algorithm
        let publicKey: Data
        let documents: Set<String>?
    }

    private struct File: Decodable {
        struct Entry: Decodable {
            let algorithm: String
            let publicKey: String
            let documents: [String]?
        }

        let schemaVersion: Int
        let keys: [Entry]
    }

    private struct DetachedSignature: Decodable {
        let algorithm: String
        let signature: String
    }

    /// The length of a legacy detached Ed25519 signature file, which holds the raw signature without an algorithm id.
    private static let legacySignatureBytes = 64

    let keys: [Key]

    init(keys: [Key]) {
        self.keys = keys
    }

    /// Nil when the list is unreadable or a key of a known algorithm is not a valid public key.
    init?(listData: Data) {
        guard let file = try? JSONDecoder().decode(File.self, from: listData), file.schemaVersion == 1 else {
            return nil
        }
        var keys: [Key] = []
        for entry in file.keys {
            guard let algorithm = Algorithm(rawValue: entry.algorithm) else { continue }
            guard let publicKey = Data(base64Encoded: entry.publicKey),
                Self.isValidPublicKey(publicKey, algorithm: algorithm)
            else { return nil }
            keys.append(Key(algorithm: algorithm, publicKey: publicKey, documents: entry.documents.map(Set.init)))
        }
        self.keys = keys
    }

    /// One Ed25519 key without a document limit. An invalid key gives an empty list.
    static func unrestrictedEd25519(_ publicKey: Data) -> MLCatalogTrustedKeys {
        guard isValidPublicKey(publicKey, algorithm: .ed25519) else { return MLCatalogTrustedKeys(keys: []) }
        return MLCatalogTrustedKeys(keys: [Key(algorithm: .ed25519, publicKey: publicKey, documents: nil)])
    }

    /// The list for model catalogs that ships in the app.
    static let production = bundled("ml-catalog-keys")
    /// The list for the feature switches that ships in the app.
    static let featureSwitches = bundled("feature-switch-keys")

    /// The list is empty when the bundled file is missing or invalid, so nothing verifies.
    private static func bundled(_ name: String) -> MLCatalogTrustedKeys {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json"),
            let data = try? Data(contentsOf: url),
            let keys = MLCatalogTrustedKeys(listData: data)
        else { return MLCatalogTrustedKeys(keys: []) }
        return keys
    }

    func isValidSignature(_ signature: Data, algorithm: Algorithm, for document: Data) -> Bool {
        let digest = SHA256.hash(data: document).lowercaseHexString
        return keys.contains { key in
            // The algorithm id belongs to the signature: a key verifies only signatures of its own algorithm.
            guard key.algorithm == algorithm, key.documents?.contains(digest) ?? true else { return false }
            switch key.algorithm {
            case .ed25519:
                return (try? Curve25519.Signing.PublicKey(rawRepresentation: key.publicKey))?
                    .isValidSignature(signature, for: document) ?? false
            case .mlDSA87:
                return (try? MLDSA87.PublicKey(rawRepresentation: key.publicKey))?
                    .isValidSignature(signature, for: document) ?? false
            }
        }
    }

    /// A detached signature file holds `{"algorithm": ..., "signature": base64}`, or the 64 raw bytes of a legacy
    /// Ed25519 signature.
    func isValidDetachedSignature(_ file: Data, for document: Data) -> Bool {
        if file.count == Self.legacySignatureBytes {
            return isValidSignature(file, algorithm: .ed25519, for: document)
        }
        guard let detached = try? JSONDecoder().decode(DetachedSignature.self, from: file),
            let algorithm = Algorithm(rawValue: detached.algorithm),
            let signature = Data(base64Encoded: detached.signature)
        else { return false }
        return isValidSignature(signature, algorithm: algorithm, for: document)
    }

    private static func isValidPublicKey(_ data: Data, algorithm: Algorithm) -> Bool {
        switch algorithm {
        case .ed25519: (try? Curve25519.Signing.PublicKey(rawRepresentation: data)) != nil
        case .mlDSA87: (try? MLDSA87.PublicKey(rawRepresentation: data)) != nil
        }
    }
}
