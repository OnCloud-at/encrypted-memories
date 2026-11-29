import Foundation
import Testing

@testable import PhotosCore

/// The seen record holds photo identities, so it lives sealed in the account directory and leaves with it.
@Suite struct OnThisDaySealedSeenStoreTests {
    @Test func aSavedRecordReadsBackAndHoldsNoPhotoIdentityInClearText() throws {
        let base = try makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: "a", in: base)
        let store = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: "a", keyPassword: "key")
        var record = OnThisDaySeenRecord(dayID: "gregorian-1-2026-11-28")
        record.seenUIDs = [PhotoUID(volumeID: "volume-1", nodeID: "node-1")]

        store.save(record, forAccount: "a")

        #expect(store.record(forAccount: "a") == .found(record))
        let raw = try Data(contentsOf: directory.appendingPathComponent(OnThisDaySealedSeenStore.fileName))
        #expect(raw.range(of: Data("node-1".utf8)) == nil)
        #expect(raw.range(of: Data("volume-1".utf8)) == nil)
    }

    @Test func anotherAccountOrKeyReadsNothing() throws {
        let base = try makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: "a", in: base)
        let store = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: "a", keyPassword: "key")
        store.save(OnThisDaySeenRecord(dayID: "d"), forAccount: "a")

        // Nothing is known about a record that this store cannot open; it is never taken for a missing one.
        #expect(store.record(forAccount: "b") == .unknown)
        let otherKey = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: "a", keyPassword: "other")
        #expect(otherKey.record(forAccount: "a") == .unknown)
        let otherAccount = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: "b", keyPassword: "key")
        #expect(otherAccount.record(forAccount: "b") == .unknown)
    }

    /// Sign-out purges the account directory. A save that races the purge writes nothing and brings no directory back.
    @Test func theSignOutPurgeRemovesTheRecordAndALateSaveWritesNothing() throws {
        let base = try makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: "a", in: base)
        let store = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: "a", keyPassword: "key")
        store.save(OnThisDaySeenRecord(dayID: "d"), forAccount: "a")

        #expect(LibraryDatabaseLocation.purgeAccountData(uid: "a", in: base))
        store.save(OnThisDaySeenRecord(dayID: "e"), forAccount: "a")

        #expect(store.record(forAccount: "a") == .absent)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    /// Only a missing file means no record. A file that cannot be read, or that does not decode, is unknown.
    @Test func onlyAMissingFileIsNoRecord() throws {
        let base = try makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: "a", in: base)
        let store = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: "a", keyPassword: "key")
        let url = directory.appendingPathComponent(OnThisDaySealedSeenStore.fileName)
        #expect(store.record(forAccount: "a") == .absent)

        // Sealed with the account's key, but no record inside.
        let file = AccountSealedFile(
            directory: directory, name: OnThisDaySealedSeenStore.fileName, accountUID: "a", keyPassword: "key")
        #expect(file.write(Data("not a record".utf8)))
        #expect(store.record(forAccount: "a") == .unknown)

        store.save(OnThisDaySeenRecord(dayID: "d"), forAccount: "a")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        #expect(store.record(forAccount: "a") == .unknown)
    }

    @Test @MainActor func aSaveTellsTheOtherWindowsOfTheSameAccount() throws {
        let base = try makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        // Own account identifiers: tests that run at the same time post for their own accounts.
        let account = UUID().uuidString
        let other = UUID().uuidString
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: account, in: base)
        let store = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: account, keyPassword: "key")
        var accounts: [String] = []
        let token = NotificationCenter.default.addObserver(
            forName: .onThisDaySeenRecordChanged, object: nil, queue: nil
        ) { note in
            guard let id = note.object as? String, id == account || id == other else { return }
            accounts.append(id)
        }
        defer { NotificationCenter.default.removeObserver(token) }

        store.save(OnThisDaySeenRecord(dayID: "d"), forAccount: account)
        store.save(OnThisDaySeenRecord(dayID: "d"), forAccount: other)

        #expect(accounts == [account])
    }

    private func makeBase() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
}
