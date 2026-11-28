import Foundation
import PhotosCore
import Testing

@testable import TimelineCore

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

        #expect(store.record(forAccount: "a") == record)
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

        #expect(store.record(forAccount: "b") == nil)
        let otherKey = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: "a", keyPassword: "other")
        #expect(otherKey.record(forAccount: "a") == nil)
        let otherAccount = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: "b", keyPassword: "key")
        #expect(otherAccount.record(forAccount: "b") == nil)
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

        #expect(store.record(forAccount: "a") == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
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
