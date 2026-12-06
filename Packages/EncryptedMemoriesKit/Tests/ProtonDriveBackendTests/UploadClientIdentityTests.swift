import Testing

@testable import ProtonDriveBackend
@testable import UploadCore

@Suite("Upload client identity")
struct UploadClientIdentityTests {
    @Test func identityIsStableButDistinctAcrossAccountsAndDevices() {
        let first = UploadClientIdentity.make(accountUID: "account-a", deviceIdentifier: "device-a", prefix: "test_")
        #expect(
            first == UploadClientIdentity.make(accountUID: "account-a", deviceIdentifier: "device-a", prefix: "test_"))
        #expect(
            first != UploadClientIdentity.make(accountUID: "account-b", deviceIdentifier: "device-a", prefix: "test_"))
        #expect(
            first != UploadClientIdentity.make(accountUID: "account-a", deviceIdentifier: "device-b", prefix: "test_"))
        #expect(first.hasPrefix("test_"))
    }

    /// The identity of this host: the ledger must accept it, or it never remembers this installation's identities.
    @Test func productionIdentityIsAcceptedByTheLedger() {
        let identity = UploadClientIdentity.make(accountUID: "account-a", deviceIdentifier: "device-a")
        #expect(UploadClientUIDLedger.isClientUID(identity))
        #if os(macOS)
            #expect(identity.hasPrefix(UploadClientUIDPrefix.macOS.rawValue))
        #elseif os(iOS)
            #expect(identity.hasPrefix(UploadClientUIDPrefix.iOS.rawValue))
        #else
            #expect(identity.hasPrefix(UploadClientUIDPrefix.apple.rawValue))
        #endif
    }

    @Test(arguments: UploadClientUIDPrefix.allCases)
    func everyPlatformPrefixBuildsAnIdentityTheLedgerAccepts(prefix: UploadClientUIDPrefix) {
        let identity = UploadClientIdentity.make(
            accountUID: "account-a", deviceIdentifier: "device-a", prefix: prefix.rawValue)
        #expect(UploadClientUIDLedger.isClientUID(identity))
    }
}
