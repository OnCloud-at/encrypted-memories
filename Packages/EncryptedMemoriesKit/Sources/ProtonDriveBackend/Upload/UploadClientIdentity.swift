import CryptoKit
import Foundation
import PhotosCore
import ProtonAuth
import UploadCore

/// Proton's upload client identity is per account and installation, not merely per account. Keeping
/// devices distinct lets the backend tell another device's live draft from this installation's own
/// interrupted draft while exposing neither raw identifier.
enum UploadClientIdentity {
    static func make(accountUID: String, deviceIdentifier: String, prefix: String = platformPrefix) -> String {
        let digest = SHA256.hash(data: Data((accountUID + deviceIdentifier).utf8))
        return prefix + digest.lowercaseHexString
    }

    private static var platformPrefix: String {
        #if os(macOS)
            "macOS_"
        #elseif os(iOS)
            "iOS_"
        #else
            "apple_"
        #endif
    }
}

/// The Keychain item of `UploadClientLedgerKeychainStore` as the storage of the shared ledger.
struct UploadClientLedgerKeychainStorage: UploadClientUIDLedgerStorage {
    let store: UploadClientLedgerKeychainStore

    func loadLedger() throws -> Data? { try store.load() }
    func saveLedger(_ data: Data) throws { try store.save(data) }
}
