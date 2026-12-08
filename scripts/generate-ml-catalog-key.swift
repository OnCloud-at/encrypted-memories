#!/usr/bin/env swift
import CryptoKit
import Foundation

// Creates one ML-DSA-87 key that signs the model catalog. The key exists only in memory.
// The 32-byte seed goes to standard output once, as base64, and nowhere else: no log and no file.
// The public key goes as base64 to PUBLIC_KEY_FILE, which must not exist yet.
// Run it once for the active key and once for the reserve key. Tools/MLModels/README.md lists the next steps.

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    fputs("Usage: generate-ml-catalog-key.swift PUBLIC_KEY_FILE\n", stderr)
    exit(2)
}
let publicKeyFile = URL(fileURLWithPath: arguments[1])
do {
    let key = try MLDSA87.PrivateKey()
    // Write the public key first, never over an existing file: when the write fails, the seed never appears.
    try Data((key.publicKey.rawRepresentation.base64EncodedString() + "\n").utf8)
        .write(to: publicKeyFile, options: .withoutOverwriting)
    print(key.seedRepresentation.base64EncodedString())
} catch {
    fputs("Key generation failed: \(error)\n", stderr)
    exit(1)
}
