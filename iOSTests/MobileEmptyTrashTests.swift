import Foundation
import PhotoLibraryBackupAdapter
import PhotosCore
import SQLite3
import Testing
import UploadCore

@testable import EncryptedMemoriesMobile

/// Empty Recently Deleted on iPhone and iPad asks the duplicate merges first.
@MainActor @Suite struct MobileEmptyTrashTests {
    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var current: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    private actor Moves {
        private(set) var batches: [[PhotoUID]] = []
        func append(_ uids: [PhotoUID]) { batches.append(uids) }
    }

    private final class StoreBox: @unchecked Sendable {
        private let lock = NSLock()
        private var held: PendingBackupManifestStore?
        var store: PendingBackupManifestStore? {
            get { lock.withLock { held } }
            set { lock.withLock { held = newValue } }
        }
    }

    private func makeLibrary(confirmsNoPendingMerges: Bool) async throws -> (MobileLibraryModel, Count) {
        let fixture = try await MobileSignedInFixture(itemsPerSection: 2)
        let emptied = Count()
        var backend = MobileFixtureBackend(sections: fixture.sections, thumbnails: [:])
        backend.trashEmptier = { emptied.increment() }
        let model = MobileLibraryModel()
        fixture.install(
            into: model, backend: backend, sections: fixture.sections, thumbnailFeed: fixture.feed,
            thumbnailCache: fixture.cache)
        model.installIsolatedDuplicatesForTesting(
            MobileFixtureDuplicates(groups: [], confirmsNoPendingMerges: confirmsNoPendingMerges))
        return (model, emptied)
    }

    @Test func anOpenMergeThatCannotBeCheckedKeepsRecentlyDeleted() async throws {
        let (model, emptied) = try await makeLibrary(confirmsNoPendingMerges: false)

        await #expect(throws: RecentlyDeletedEmptying.PendingMergeCheck.self) {
            try await model.emptyTrash()
        }
        #expect(emptied.current == 0, "nothing is deleted while a merge waits for its check")
    }

    @Test func localOnlyEmptyingSkipsProtonAndTheMergeCheck() async throws {
        let (model, emptied) = try await makeLibrary(confirmsNoPendingMerges: false)

        let checks = Count()
        model.installIsolatedDuplicatesForTesting(countingDuplicates(checks))

        try await model.emptyTrash(includesProtonTrash: false)

        #expect(emptied.current == 0)
        #expect(checks.current == 0, "local-only emptying must not consult the merge check")
    }

    @Test(arguments: [false, true])
    func pendingRemovalPrecedesProtonAndFailureStopsIt(storeFails: Bool) async throws {
        let fixture = try await MobileSignedInFixture(itemsPerSection: 2)
        let model = MobileLibraryModel()
        let source = PendingSourceKey(kind: .photoLibraryAsset, identifier: "fixture-paused-photo")
        let emptied = Count()
        let storeBox = StoreBox()
        var backend = MobileFixtureBackend(sections: fixture.sections, thumbnails: [:])
        backend.trashEmptier = {
            #expect(
                storeBox.store?.sourceState(for: source)?.listedInTrash == false,
                "pending removal must finish before Proton")
            emptied.increment()
        }
        fixture.install(
            into: model, backend: backend, sections: fixture.sections, thumbnailFeed: fixture.feed,
            thumbnailCache: fixture.cache)
        model.installIsolatedDuplicatesForTesting(MobileFixtureDuplicates(groups: []))
        let pending = try MobilePendingOwnerFixture(
            model: model, canUpload: true, remote: PendingRemote(),
            prepare: { #expect($0.installPausedBackupFixtureForTesting()) })
        let store = pending.store
        storeBox.store = store
        do {
            let session = pending.session
            #expect(await eventually { session.pendingSnapshot.tiles.contains { $0.item.uid == source.localUID } })
            #expect(await session.delete([source.localUID]))
            #expect(model.pendingTrash.isEmpty, "a photo that leaves the backup is not in Recently Deleted")
            // An earlier version listed the exclusion there. Another exclusion keeps that entry.
            try WriteLock(url: pending.storeURL).commit("UPDATE source_state SET listed_in_trash=1;")
            #expect(await session.delete([source.localUID]))
            #expect(await eventually { model.pendingTrash.localUIDs == [source.localUID] })
            #expect(store.sourceState(for: source)?.listedInTrash == true)

            if storeFails {
                // Another connection holds the write lock, so the removal fails with SQLITE_BUSY while the store
                // stays readable. A closed store would not do: every later publish of the pending coordinator then
                // shows empty lists, and its throttled publish lands before or after the check depending on the
                // speed of the runner (#1722).
                let lock = try WriteLock(url: pending.storeURL)
                await #expect(throws: CancellationError.self) { try await model.emptyTrash() }
                lock.release()
                #expect(emptied.current == 0, "a failed pending removal must stop before Proton")
                #expect(store.sourceState(for: source)?.listedInTrash == true)
                #expect(model.pendingTrash.localUIDs == [source.localUID])
            } else {
                try await model.emptyTrash()
                #expect(emptied.current == 1)
                #expect(store.sourceState(for: source)?.listedInTrash == false)
                #expect(await eventually { model.pendingTrash.isEmpty })
            }
        } catch {
            await pending.close()
            throw error
        }
        await pending.close()
    }

    @Test func aMixedDeleteMovesOnlyTheSelectedCloudPhotos() async throws {
        let fixture = try await MobileSignedInFixture(itemsPerSection: 2)
        let model = MobileLibraryModel()
        let source = PendingSourceKey(kind: .photoLibraryAsset, identifier: "fixture-paused-photo")
        let moved = Moves()
        var backend = MobileFixtureBackend(sections: fixture.sections, thumbnails: [:])
        backend.trashWriter = { await moved.append($0) }
        fixture.install(
            into: model, backend: backend, sections: fixture.sections, thumbnailFeed: fixture.feed,
            thumbnailCache: fixture.cache)
        let cloud = try #require(fixture.sections.first?.items.first?.uid)
        let pending = try MobilePendingOwnerFixture(
            model: model, canUpload: true, remote: PendingRemote(),
            prepare: { #expect($0.installPausedBackupFixtureForTesting()) })
        do {
            let session = pending.session
            #expect(await eventually { session.pendingSnapshot.tiles.contains { $0.item.uid == source.localUID } })
            try await model.trashItems(model.prepareTrash([cloud, source.localUID]))
            #expect(await moved.batches == [[cloud]])
            #expect(pending.store.sourceState(for: source)?.desired == .excluded)
        } catch {
            await pending.close()
            throw error
        }
        await pending.close()
    }

    @Test func withoutABackendEmptyingDoesNothing() async throws {
        let model = MobileLibraryModel()
        let checks = Count()
        model.installIsolatedDuplicatesForTesting(countingDuplicates(checks))

        try await model.emptyTrash()

        #expect(checks.current == 0)
        #expect(model.pendingGrid == nil)
    }

    /// A second connection that holds the write lock of a database until `release()`.
    private final class WriteLock {
        private var handle: OpaquePointer?

        init(url: URL) throws {
            try #require(sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            // The store may be in the middle of its own write; wait for it instead of failing.
            sqlite3_busy_timeout(handle, 10_000)
            try #require(sqlite3_exec(handle, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK)
        }

        func commit(_ sql: String) throws {
            try #require(sqlite3_exec(handle, sql + "COMMIT;", nil, nil, nil) == SQLITE_OK)
            release()
        }

        func release() {
            guard let handle else { return }
            sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            sqlite3_close(handle)
            self.handle = nil
        }

        deinit { release() }
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        await yieldUntil(timeout: .seconds(10), condition)
    }

    private func countingDuplicates(_ checks: Count) -> MobileFixtureDuplicates {
        MobileFixtureDuplicates(
            groups: [], confirmsNoPendingMerges: false, onConfirmNoPendingMerges: { checks.increment() })
    }

    private struct PendingRemote: PendingRemoteEffects {
        func restore(_ uids: [PhotoUID]) async -> PendingBatchEffectResult { .done }
        func setFavorite(_ uid: PhotoUID, favorite: Bool) async -> PendingEffectResult { .done }
        func addToAlbum(_ uid: PhotoUID, albumID: String) async -> PendingEffectResult { .done }
    }

    @Test func withoutAnOpenMergeRecentlyDeletedIsEmptied() async throws {
        let (model, emptied) = try await makeLibrary(confirmsNoPendingMerges: true)

        try await model.emptyTrash()

        #expect(emptied.current == 1)
    }
}
