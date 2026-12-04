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
        // A save for another account writes nothing over this account's record.
        #expect(!store.save(OnThisDaySeenRecord(dayID: "other"), forAccount: "b"))
        #expect(store.record(forAccount: "a") == .found(OnThisDaySeenRecord(dayID: "d")))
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

    // MARK: Hidden memories

    /// The hidden memories have their own sealed file next to the seen record. A file sealed under another name does
    /// not open under its name, even with hidden memories inside, and sign-out removes it with the account.
    @Test func theHiddenMemoriesLiveInTheirOwnSealedFileAndLeaveWithTheAccount() throws {
        let base = try makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: "a", in: base)
        let hiddenStore = OnThisDaySealedHiddenStore(accountDirectory: directory, accountID: "a", keyPassword: "key")
        var hidden = OnThisDayHiddenSet()
        hidden.hide(PhotoUID(volumeID: "volume-1", nodeID: "node-1"), capturedAt: Date(), at: Date())
        #expect(hiddenStore.record(forAccount: "a") == .absent)

        hiddenStore.save(hidden, forAccount: "a")

        #expect(OnThisDaySealedHiddenStore.fileName != OnThisDaySealedSeenStore.fileName)
        #expect(hiddenStore.record(forAccount: "a") == .found(hidden))
        let hiddenURL = directory.appendingPathComponent(OnThisDaySealedHiddenStore.fileName)
        let raw = try Data(contentsOf: hiddenURL)
        #expect(raw.range(of: Data("node-1".utf8)) == nil)

        let otherName = AccountSealedFile(
            directory: directory, name: OnThisDaySealedSeenStore.fileName, accountUID: "a", keyPassword: "key")
        #expect(otherName.write(try JSONEncoder().encode(hidden)))
        try FileManager.default.removeItem(at: hiddenURL)
        try FileManager.default.moveItem(
            at: directory.appendingPathComponent(OnThisDaySealedSeenStore.fileName), to: hiddenURL)
        #expect(hiddenStore.record(forAccount: "a") == .unknown)

        #expect(LibraryDatabaseLocation.purgeAccountData(uid: "a", in: base))
        #expect(hiddenStore.record(forAccount: "a") == .absent)
        #expect(!hiddenStore.save(hidden, forAccount: "a"))
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    /// A photo that one window shows again stays shown when another window, which still holds it hidden, saves.
    @Test func aShowAgainInOneWindowIsNotUndoneByTheSaveOfAnother() throws {
        let base = try makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: "a", in: base)
        let store = OnThisDaySealedHiddenStore(accountDirectory: directory, accountID: "a", keyPassword: "key")
        let one = SealedRecordKeeper(accountID: "a", store: store)
        let other = SealedRecordKeeper(accountID: "a", store: store)
        let first = PhotoUID(volumeID: "v", nodeID: "first")
        let second = PhotoUID(volumeID: "v", nodeID: "second")

        var mine = one.record(joinedInto: OnThisDayHiddenSet())
        mine.hide(first, capturedAt: Date(), at: Date())
        one.keep(mine, saves: true)
        var theirs = other.record(joinedInto: OnThisDayHiddenSet())
        theirs.showAgain(first, at: Date().addingTimeInterval(1))
        other.keep(theirs, saves: true)
        // The notice of that save makes the first window read the store again. It still holds `first` as hidden; its
        // next save joins what the other window stored.
        one.readAgain()
        mine.hide(second, capturedAt: Date(), at: Date().addingTimeInterval(2))
        one.keep(mine, saves: true)

        guard case .found(let stored) = store.record(forAccount: "a") else {
            Issue.record("the hidden memories did not read back")
            return
        }
        #expect(stored.hiddenUIDs == [second])
    }

    /// A Drive scope recovery deletes the account's local data while the account stays signed in. It keeps the hidden
    /// memories, so no hidden photo shows again; the seen record and everything else go. The purge of the whole
    /// account directory then removes the hidden memories, too.
    @Test func aScopeRecoveryPurgeKeepsOnlyTheHiddenMemories() throws {
        let base = try makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        // An own account identifier: tests that run at the same time post for their own accounts.
        let uid = UUID().uuidString
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: uid, in: base)
        let hiddenStore = OnThisDaySealedHiddenStore(accountDirectory: directory, accountID: uid, keyPassword: "key")
        let seenStore = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: uid, keyPassword: "key")
        let photo = PhotoUID(volumeID: "volume-1", nodeID: "node-1")
        var hidden = OnThisDayHiddenSet()
        hidden.hide(photo, capturedAt: Date(timeIntervalSince1970: 1_700_000_000), at: Date())
        #expect(hiddenStore.save(hidden, forAccount: uid))
        #expect(seenStore.save(OnThisDaySeenRecord(dayID: "d", seenUIDs: [photo]), forAccount: uid))
        let database = LibraryDatabaseLocation.databaseFileName
        for name in [database, database + "-wal", database + "-shm", "upload-identity-v1.sqlite"] {
            try Data([1, 2, 3]).write(to: directory.appendingPathComponent(name))
        }
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("nested", isDirectory: true), withIntermediateDirectories: true)

        #expect(
            LibraryDatabaseLocation.purgeAccountData(
                uid: uid, in: base, keeping: LibraryDatabaseLocation.scopeRecoveryKeptFileNames))

        #expect(hiddenStore.record(forAccount: uid) == .found(hidden))
        #expect(seenStore.record(forAccount: uid) == .absent)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(remaining == [OnThisDaySealedHiddenStore.fileName])
        #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        #expect(LibraryDatabaseLocation.purgeAccountData(uid: uid, in: base))
        #expect(hiddenStore.record(forAccount: uid) == .absent)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    /// Sign-out and the deletion of local data run the same purge of every local root: the hidden memories leave with
    /// the account.
    @Test(arguments: [false, true])
    func theSignOutAndTheDeletionOfLocalDataRemoveTheHiddenMemories(deletesLocalData: Bool) throws {
        let base = try makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let suiteName = "hidden-purge-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let uid = UUID().uuidString
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: uid, in: base)
        let hiddenStore = OnThisDaySealedHiddenStore(accountDirectory: directory, accountID: uid, keyPassword: "key")
        var hidden = OnThisDayHiddenSet()
        hidden.hide(PhotoUID(volumeID: "volume-1", nodeID: "node-1"), capturedAt: Date(), at: Date())
        #expect(hiddenStore.save(hidden, forAccount: uid))

        if deletesLocalData {
            defaults.set(true, forKey: BackupLocalDataPurge.resetOnNextLaunchKey)
            let armed = BackupLocalDataPurge.prepareRequestedResetForLaunch(
                defaults: defaults, persistentDomainName: suiteName)
            #expect(armed)
        } else {
            BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)
        }
        let root = base.appendingPathComponent("EncryptedMemories", isDirectory: true)
        let claim = try #require(BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [root]))
        #expect(claim.perform(defaults: defaults).succeeded)

        #expect(hiddenStore.record(forAccount: uid) == .absent)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    private func makeBase() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
}
