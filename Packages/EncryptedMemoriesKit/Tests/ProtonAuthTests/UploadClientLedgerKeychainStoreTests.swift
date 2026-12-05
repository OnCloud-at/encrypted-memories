import AppleSecurityCore
import Foundation
import KeychainTestSupport
import Testing

@testable import PhotosCore
@testable import ProtonAuth

/// The Keychain item of the upload client ledger (#1631): device-local, next to the device identifier, and removed
/// with it by every purge of local data.
@Suite("Upload client ledger Keychain item")
struct UploadClientLedgerKeychainStoreTests {
    private let ledger = Data(#"["macOS_00"]"#.utf8)

    private func store(_ userID: String, _ keychain: MemoryKeychainStore) -> UploadClientLedgerKeychainStore {
        UploadClientLedgerKeychainStore(userID: userID, keychain: keychain)
    }

    @Test func theItemIsDeviceLocalNextToTheDeviceIdentifierAndNamesNoUserID() throws {
        let keychain = MemoryKeychainStore()
        try store("user-id-1", keychain).save(ledger)

        let item = try #require(keychain.storedItems.first)
        #expect(keychain.storedItems.count == 1)
        #expect(item.service == DeviceIdentityKeychainStore.defaultService)
        #expect(item.accessibility == .afterFirstUnlockThisDeviceOnly)
        #expect(item.accessGroup == nil, "the item never leaves the app's own group")
        #expect(item.account.hasPrefix(UploadClientLedgerKeychainStore.accountPrefix))
        #expect(!item.account.contains("user-id-1"), "the item names the account by a hash only")
        #expect(try store("user-id-1", keychain).load() == ledger)
    }

    @Test func twoAccountsDoNotShareALedger() throws {
        let keychain = MemoryKeychainStore()
        try store("user-id-1", keychain).save(ledger)

        #expect(try store("user-id-2", keychain).load() == nil)
        #expect(keychain.storedItems.count == 1)
    }

    @Test func aKeychainThatCannotBeReadThrows() {
        let keychain = MemoryKeychainStore()
        keychain.failure = errSecInteractionNotAllowed

        #expect(throws: AppleSecurityError(operation: .read, status: errSecInteractionNotAllowed)) {
            try store("user-id-1", keychain).load()
        }
    }

    /// The sign-out purge and the account removal run `purgeKeychain`, which removes the ledger with the identifier.
    @Test func theSignOutPurgeRemovesTheLedgerWithTheDeviceIdentifier() throws {
        let keychain = MemoryKeychainStore()
        let identity = DeviceIdentityKeychainStore(
            service: DeviceIdentityKeychainStore.defaultService, account: "installation", keychain: keychain)
        _ = identity.loadOrCreate()
        try store("user-id-1", keychain).save(ledger)
        try store("user-id-2", keychain).save(ledger)

        try ProtonAuthLocalDataPurge.purgeKeychain(using: keychain)

        #expect(keychain.storedItems.isEmpty)
        #expect(try store("user-id-1", keychain).load() == nil)
        #expect(try store("user-id-2", keychain).load() == nil)
    }

    /// The deletion of local data from Settings runs the same purge at the next launch.
    @Test func theDeletionOfLocalDataRemovesTheLedger() async throws {
        let suite = "ledger-reset-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keychain = MemoryKeychainStore()
        try store("user-id-1", keychain).save(ledger)
        defaults.set(true, forKey: BackupLocalDataPurge.resetOnNextLaunchKey)
        #expect(BackupLocalDataPurge.prepareRequestedResetForLaunch(defaults: defaults, persistentDomainName: suite))
        let claim = try #require(BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [root]))

        #expect(
            await ProtonAuthLocalDataPurge.performStartupOffMain(
                claim: claim, defaults: SendableUserDefaults(defaults), unusedNetworkStorePurge: { true },
                plaintextPurge: { true },
                purgeKeychain: { try ProtonAuthLocalDataPurge.purgeKeychain(using: keychain) }
            ))

        #expect(try store("user-id-1", keychain).load() == nil)
    }
}
