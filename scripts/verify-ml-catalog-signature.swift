#!/usr/bin/env swift
import CryptoKit
import Foundation

private struct ActiveCatalogObject: Codable {
    let name: String
    let path: String
    let sha256: String
    let bytes: Int64
}

private struct ActiveCatalogPayload: Codable {
    let schemaVersion: Int
    let pairID: String
    let catalogSequence: UInt64
    let objects: [ActiveCatalogObject]
}

private struct ActiveCatalogPointer: Codable {
    let payload: ActiveCatalogPayload
    let signature: String
    let algorithm: String?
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
        let digest = SHA256.hash(data: document).map { String(format: "%02x", $0) }.joined()
        return keys.contains { entry in
            guard entry.algorithm == algorithm, entry.documents?.contains(digest) ?? true,
                let publicKey = Data(base64Encoded: entry.publicKey)
            else { return false }
            switch algorithm {
            case "ed25519":
                return (try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey))?
                    .isValidSignature(signature, for: document) ?? false
            case "ml-dsa-87":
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
        guard let object = try? JSONSerialization.jsonObject(with: file) as? [String: String],
            let algorithm = object["algorithm"],
            let signature = object["signature"].flatMap({ Data(base64Encoded: $0) })
        else { return false }
        return isValidSignature(signature, algorithm: algorithm, for: document)
    }

    /// The ML-DSA-87 keys without a document limit: the keys that sign new catalogs.
    var signingKeys: [String] {
        keys.filter { $0.algorithm == "ml-dsa-87" && $0.documents == nil }.map(\.publicKey)
    }
}

private let defaultKeysFile = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Packages/EncryptedMemoriesKit/Sources/MLSearchAppleAdapter/Resources/ml-catalog-keys.json")

private func fail(_ message: String) -> Never {
    fputs(message + "\n", stderr)
    exit(1)
}

private func verifyDetachedSignature(catalog: String, signature: String, keys: TrustedKeyList) throws {
    let document = try Data(contentsOf: URL(fileURLWithPath: catalog))
    let signatureFile = try Data(contentsOf: URL(fileURLWithPath: signature))
    guard keys.isValidDetachedSignature(signatureFile, for: document) else { fail("Catalog signature is invalid") }
    print("Catalog signature is valid")
}

private func verifyPointerSignature(pointerPath: String, keys: TrustedKeyList) throws -> Data {
    let data = try Data(contentsOf: URL(fileURLWithPath: pointerPath))
    let pointer = try JSONDecoder().decode(ActiveCatalogPointer.self, from: data)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let payload = try encoder.encode(pointer.payload)
    guard let signature = Data(base64Encoded: pointer.signature),
        keys.isValidSignature(signature, algorithm: pointer.algorithm ?? "ed25519", for: payload)
    else { fail("Active pointer signature is invalid") }
    return payload
}

/// The readiness check: the list holds an active and a reserve signing key, and the seed belongs to one of them.
/// It prints no key material.
private func checkSigningSeed(seedPath: String, keys: TrustedKeyList) throws {
    let seed = try Data(contentsOf: URL(fileURLWithPath: seedPath))
    guard keys.signingKeys.count >= 2 else {
        fail(
            "The trusted key list holds \(keys.signingKeys.count) ML-DSA-87 signing key(s); it needs the active and the reserve key"
        )
    }
    guard seed.count == 32, let key = try? MLDSA87.PrivateKey(seedRepresentation: seed, publicKey: nil) else {
        fail("The signing seed is not a 32-byte ML-DSA-87 seed")
    }
    guard keys.signingKeys.contains(key.publicKey.rawRepresentation.base64EncodedString()) else {
        fail("The signing seed does not match a listed ML-DSA-87 key")
    }
    print("The signing seed matches a listed ML-DSA-87 key; the list holds \(keys.signingKeys.count) signing keys")
}

do {
    var arguments = Array(CommandLine.arguments.dropFirst())
    var keysFile = defaultKeysFile
    if arguments.count >= 2, arguments[0] == "--keys" {
        keysFile = URL(fileURLWithPath: arguments[1])
        arguments.removeFirst(2)
    }
    let keys = try JSONDecoder().decode(TrustedKeyList.self, from: Data(contentsOf: keysFile))
    guard keys.schemaVersion == 1 else { fail("Unsupported trusted catalog key list") }
    guard keys.holdsOnlyValidKnownKeys else {
        fail("The trusted catalog key list holds an invalid key of a known algorithm")
    }
    switch (arguments.count, arguments.first) {
    case (2, "--pointer"):
        _ = try verifyPointerSignature(pointerPath: arguments[1], keys: keys)
        print("Active pointer signature is valid")
    case (2, "--pointer-payload"):
        let payload = try verifyPointerSignature(pointerPath: arguments[1], keys: keys)
        FileHandle.standardOutput.write(payload)
    case (2, "--signing-seed"):
        try checkSigningSeed(seedPath: arguments[1], keys: keys)
    case (2, _):
        try verifyDetachedSignature(catalog: arguments[0], signature: arguments[1], keys: keys)
    default:
        fputs(
            "Usage: verify-ml-catalog-signature.swift [--keys FILE] CATALOG SIGNATURE\n"
                + "       verify-ml-catalog-signature.swift [--keys FILE] --pointer ACTIVE_PAIR\n"
                + "       verify-ml-catalog-signature.swift [--keys FILE] --pointer-payload ACTIVE_PAIR\n"
                + "       verify-ml-catalog-signature.swift [--keys FILE] --signing-seed SEED_FILE\n",
            stderr
        )
        exit(2)
    }
} catch {
    fail("Catalog verification failed: \(error)")
}
