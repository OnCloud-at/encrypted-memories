import AppleSecurityCore
import Foundation
import KeychainTestSupport
import PhotosCore
import Testing
import UploadCore

@testable import ProtonAuth
@testable import ProtonDriveBackend

/// The shared ledger over the Keychain item, as the bridge builds it before the first upload of a sign-in (#1631).
@Suite("Upload client ledger over the Keychain")
struct UploadClientLedgerBridgeTests {
    private func ledger(_ userID: String, _ keychain: MemoryKeychainStore) -> UploadClientUIDLedger {
        UploadClientUIDLedger(
            storage: UploadClientLedgerKeychainStorage(
                store: UploadClientLedgerKeychainStore(userID: userID, keychain: keychain)))
    }

    private func clientUID(_ account: String) -> String {
        UploadClientIdentity.make(accountUID: account, deviceIdentifier: "device", prefix: "macOS_")
    }

    @Test func aSignInRecordsItsClientUIDAndALaterSignInStillKnowsIt() {
        let keychain = MemoryKeychainStore()
        let first = clientUID("session-1")
        let second = clientUID("session-2")

        #expect(ledger("user", keychain).record(first))
        #expect(ledger("user", keychain).record(second))

        #expect(ledger("user", keychain).recordedClientUIDs() == [first, second])
        #expect(ledger("other-user", keychain).recordedClientUIDs().isEmpty)
    }

    @Test func anUnavailableKeychainCountsAsAnEmptyLedger() {
        let keychain = MemoryKeychainStore()
        #expect(ledger("user", keychain).record(clientUID("session-1")))
        keychain.failure = errSecInteractionNotAllowed
        let failures = PhotoDiagnostics.shared.counter("upload.clientLedger.readFailed")

        #expect(ledger("user", keychain).recordedClientUIDs().isEmpty, "no draft counts as own work (fail closed)")
        #expect(!ledger("user", keychain).record(clientUID("session-2")))
        #expect(PhotoDiagnostics.shared.counter("upload.clientLedger.readFailed") == failures + 2)
    }

    /// The ledger is keyed by the stable user ID, which stays the same across sign-ins.
    @Test func theAccountDataCarriesTheStableUserID() throws {
        let addresses = Data(#"{"Addresses":[]}"#.utf8)
        func userID(_ users: String) throws -> String? {
            try DriveSession.decodeAccountData(users: Data(users.utf8), addresses: addresses).userID
        }

        #expect(try userID(#"{"User":{"ID":"user-1","Keys":[]}}"#) == "user-1")
        #expect(try userID(#"{"User":{"Keys":[]}}"#) == nil)
        #expect(try userID(#"{"User":{"ID":"","Keys":[]}}"#) == nil)
    }

    @Test func theSignOutPurgeEmptiesTheLedger() throws {
        let keychain = MemoryKeychainStore()
        #expect(ledger("user", keychain).record(clientUID("session-1")))

        try ProtonAuthLocalDataPurge.purgeKeychain(using: keychain)

        #expect(ledger("user", keychain).recordedClientUIDs().isEmpty)
    }
}
