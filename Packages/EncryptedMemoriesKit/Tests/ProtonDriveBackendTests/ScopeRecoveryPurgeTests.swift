import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend

/// A Drive scope recovery deletes the local data of the lost scope while the account stays signed in. What the person
/// chose for the account stays: the hidden On This Day memories.
@Suite struct ScopeRecoveryPurgeTests {
    @Test func theScopeRecoveryPurgeKeepsTheHiddenMemoriesAndDeletesTheRest() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("scope-recovery-purge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = ProtonDriveBackendPolicy(
            sdkCacheDirectory: root.appendingPathComponent("sdk", isDirectory: true),
            libraryDatabaseBaseDirectory: root.appendingPathComponent("library", isDirectory: true))
        // An own account identifier: tests that run at the same time post for their own accounts.
        let uid = UUID().uuidString
        try FileManager.default.createDirectory(at: policy.sdkCacheDirectory, withIntermediateDirectories: true)
        for name in SDKMetadataStore.metadataFileNames(uid: uid) {
            try Data([1]).write(to: policy.sdkCacheDirectory.appendingPathComponent(name))
        }
        let base = policy.libraryDatabaseBaseDirectory
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: uid, in: base)
        try Data([1]).write(to: LibraryDatabaseLocation.databaseURL(uid: uid, in: base))
        let hiddenStore = OnThisDaySealedHiddenStore(accountDirectory: directory, accountID: uid, keyPassword: "key")
        let seenStore = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: uid, keyPassword: "key")
        var hidden = OnThisDayHiddenSet()
        hidden.hide(
            PhotoUID(volumeID: "volume", nodeID: "node"), capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
            at: Date())
        #expect(hiddenStore.save(hidden, forAccount: uid))
        #expect(seenStore.save(OnThisDaySeenRecord(dayID: "d"), forAccount: uid))

        #expect(DriveSDKBridge.purgeMetadataForScopeRecovery(uid: uid, policy: policy))

        #expect(hiddenStore.record(forAccount: uid) == .found(hidden))
        #expect(seenStore.record(forAccount: uid) == .absent)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(remaining == [OnThisDaySealedHiddenStore.fileName])
        #expect(try FileManager.default.contentsOfDirectory(atPath: policy.sdkCacheDirectory.path).isEmpty)
    }
}
