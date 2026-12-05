import AppleSecurityCore
import CryptoKit
import Foundation
import PhotosCore

/// Device-local item that holds the ledger of this installation's upload client identities for one account. It
/// shares the service of the device identifier, so the sign-out purge, the account removal and the deletion of
/// local data (`ProtonAuthLocalDataPurge.purgeKeychain`) remove it together with that identifier. It never
/// synchronizes through iCloud Keychain. The item names the account by a hash of the stable user ID, never by the
/// user ID itself; the item data is the ledger that the shared upload core encodes.
public struct UploadClientLedgerKeychainStore: Sendable {
    static let accountPrefix = "client-uid-ledger."
    /// The service of the device identifier, which every purge of local data removes.
    static var service: String { DeviceIdentityKeychainStore.defaultService }

    private let item: AppleKeychainItem
    private let keychain: any AppleKeychainStoring

    public init(userID: String, keychain: any AppleKeychainStoring = SystemAppleKeychainStore()) {
        self.item = AppleKeychainItem(
            service: Self.service,
            account: Self.account(forUserID: userID),
            accessibility: .afterFirstUnlockThisDeviceOnly
        )
        self.keychain = keychain
    }

    /// The stored ledger, or nil when none exists. Throws when the Keychain cannot be read.
    public func load() throws -> Data? {
        try keychain.data(for: item)
    }

    /// Replaces the stored ledger in one Keychain write.
    public func save(_ data: Data) throws {
        try keychain.setData(data, for: item)
    }

    static func account(forUserID userID: String) -> String {
        accountPrefix + SHA256.hash(data: Data(("client-uid-ledger|" + userID).utf8)).lowercaseHexString
    }
}
