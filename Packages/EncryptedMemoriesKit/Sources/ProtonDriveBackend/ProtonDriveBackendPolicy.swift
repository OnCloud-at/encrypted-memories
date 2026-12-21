import Foundation
import PhotosCore
import ProtonAuth
import UploadCore

public typealias PhotosBackend = PhotosRepository
    & ThumbnailProvider
    & ThumbnailBatchLoader
    & FullMediaProvider
    & OriginalByteStreamProvider
    & OriginalFileProvider
    & VideoStreamProvider
    & PhotoMetadataProvider
    & BurstGroupProvider
    & PhotoLibraryProvider
    & FavoritesProvider
    & PhotoLibrarySaving
    & TrashProvider

/// The video-block cache budget is not part of this policy. `DiskCacheBudgetPolicy.videoBudget` is the
/// single source, and `VideoByteRangeCache` applies it.
public struct ProtonDriveBackendPolicy: Sendable, Equatable {
    public let sdkCacheDirectory: URL
    public let libraryDatabaseBaseDirectory: URL
    public let libraryDatabasePolicy: LibraryDatabasePolicy

    public init(
        sdkCacheDirectory: URL,
        libraryDatabaseBaseDirectory: URL = LibraryDatabaseLocation.defaultBaseDirectory(),
        libraryDatabasePolicy: LibraryDatabasePolicy = .conservative
    ) {
        self.sdkCacheDirectory = sdkCacheDirectory
        self.libraryDatabaseBaseDirectory = libraryDatabaseBaseDirectory
        self.libraryDatabasePolicy = libraryDatabasePolicy
    }

    public static func standard(
        libraryDatabasePolicy: LibraryDatabasePolicy = .conservative
    ) -> Self {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return Self(
            sdkCacheDirectory: caches.appendingPathComponent("EncryptedMemories/sdk", isDirectory: true),
            libraryDatabasePolicy: libraryDatabasePolicy
        )
    }

    public static let desktopLibraryDatabasePolicy = LibraryDatabasePolicy(
        mmapBytes: 268_435_456,
        cacheSizeKiB: 8_192,
        busyTimeoutMs: 3_000,
        journalSizeLimitBytes: 16 * 1024 * 1024,
        walCheckpointRowThreshold: 10_000
    )

    public static let mobileLibraryDatabasePolicy = LibraryDatabasePolicy(
        mmapBytes: 0,
        cacheSizeKiB: 2_048,
        busyTimeoutMs: 3_000,
        journalSizeLimitBytes: 8 * 1024 * 1024,
        walCheckpointRowThreshold: 5_000
    )
}

public enum ProtonDriveBackendFactory {
    public static func makeFacade(
        session: ProtonSession,
        store: SessionKeychainStore,
        policy: ProtonDriveBackendPolicy
    ) async throws -> ProtonClientFacade {
        try await makeFacade(
            session: session, store: store, policy: policy, defaults: .standard,
            openBridge: { session, store, policy in
                try await DriveSDKBridge(session: session, store: store, policy: policy)
            })
    }

    /// `openBridge` is the seam: the step that starts the Drive SDK bridge and so contacts Proton. The public overload
    /// passes the real one; a test passes a stand-in to prove what runs before the bridge opens.
    static func makeFacade(
        session: ProtonSession,
        store: SessionKeychainStore,
        policy: ProtonDriveBackendPolicy,
        defaults: UserDefaults,
        openBridge: (ProtonSession, SessionKeychainStore, ProtonDriveBackendPolicy) async throws -> DriveSDKBridge
    ) async throws -> ProtonClientFacade {
        #if ENCRYPTED_MEMORIES_UPGRADE_TEST
            if UpgradeTestProbe.isRequested {
                return try await ProtonClientFacade.makeUpgradeTestFacade(
                    accountUID: session.uid, keyPassword: session.keyPassword, policy: policy)
            }
        #endif
        // A scope recovery whose purge did not finish runs it again first; the account opens no store on its leftovers.
        let uid = session.uid
        try await Task.detached(priority: .utility) {
            try retryPendingScopeRecoveryPurge(uid: uid, policy: policy, defaults: defaults)
        }.value
        let bridge = try await openBridge(session, store, policy)
        await bridge.startTrashedSeriesRestoreReplay()
        let accountDataDirectory = bridge.uploadManifestURL.deletingLastPathComponent()
        let sourceInventoryStore = LibrarySourceInventoryStore(
            directory: accountDataDirectory,
            accountUID: session.uid,
            encryptionKey: LibrarySourceInventoryKeyDerivation.key(
                accountUID: session.uid,
                keyPassword: session.keyPassword
            ),
            policy: policy.libraryDatabasePolicy
        )
        let librarySources = LibrarySourceCoordinator(
            remote: bridge.makeAlbumCatalogBackend(),
            thumbnailLoader: bridge,
            inventoryStore: sourceInventoryStore,
            didAdmitPrimaryInventory: { [weak bridge] items in await bridge?.authoritativeLibraryAdmitted(items) }
        )
        await librarySources.prepare()
        // Before any consumer binds: the first cache sweep keeps the thumbnails of the photos in Recently Deleted,
        // and an incomplete report (the stored listing could not be read) holds every thumbnail sweep.
        let recentlyDeleted = await bridge.recentlyDeletedReport()
        await librarySources.setIdentitiesOutsideInventory(
            recentlyDeleted.uids, sequence: recentlyDeleted.sequence, isComplete: recentlyDeleted.isComplete)
        SDKCapabilities.current.log()
        // Opening account-scoped SQLite stores is synchronous. Prepare them on a utility executor before the
        // facade's MainActor composition so account activation does not block the UI executor on disk I/O.
        let preparedStores = await Task.detached(priority: .utility) {
            let identityComposition = bridge.makeUploadIdentityResolver()
            let settlementStore = UploadManualSettlementStore(
                url: bridge.uploadManifestURL
                    .deletingLastPathComponent()
                    .appendingPathComponent(UploadManualSettlementStore.databaseFileName),
                policy: bridge.uploadManifestPolicy
            )
            return (identityComposition, settlementStore)
        }.value
        return await MainActor.run {
            ProtonClientFacade.make(
                bridge: bridge,
                librarySources: librarySources,
                identityComposition: preparedStores.0,
                settlementStore: preparedStores.1
            )
        }
    }

    /// Marks the start of a Drive scope recovery of this signed-in session: from now on, a stop anywhere in the
    /// recovery (a quit, a crash, a teardown that fails) leaves the purge pending, and the next opening of the account
    /// runs it before any store opens. macOS and the shared iOS driver call it first, before the teardown starts.
    /// Only a complete purge removes the marker.
    public static func markScopeRecoveryStarted(uid: String, defaults: UserDefaults = .standard) {
        ScopeRecoveryPurgeMarker.mark(uid: uid, defaults: defaults)
    }

    /// Deletes the local data of the lost Drive scope while the account stays signed in; macOS, iOS and iPadOS call it
    /// after their scope-recovery teardown. Local exclusions and hidden memories stay.
    /// Never use it for sign-out: that purge removes everything.
    ///
    /// Returns true when nothing but the kept files is left of the account blobs, the SDK metadata and the account
    /// directory, and removes the marker then. The clear of the video byte cache is not part of the result. A false result is counted in
    /// the diagnostics and leaves the marker set (it writes the marker itself when `markScopeRecoveryStarted` was not
    /// called), so `retryPendingScopeRecoveryPurge` runs the
    /// purge again at the next opening of the account. The caller must not report the recovery as done and must not
    /// open the account.
    public static func purgeLocalAccountDataForScopeRecovery(
        uid: String, policy: ProtonDriveBackendPolicy, defaults: UserDefaults = .standard,
        videoCache: VideoByteRangeCache = .shared
    ) -> Bool {
        let purged = DriveSDKBridge.purgeMetadataForScopeRecovery(uid: uid, policy: policy) {
            // The next account prewarms map tiles only after it opened the Map itself.
            defaults.removeObject(forKey: AppSettingsKey.libraryMapViewportSize)
            videoCache.clearAll()
            return AccountDataCache.clear(uid: uid, in: policy.sdkCacheDirectory)
        }
        guard purged else {
            PhotoDiagnostics.shared.increment(ScopeRecoveryPurgeMarker.incompleteCounterKey)
            // A partial purge stays pending whatever the caller did before: a caller that never marked the start of
            // the recovery must not leave the next opening free to open the stores on the leftovers. Marking is
            // idempotent.
            ScopeRecoveryPurgeMarker.mark(uid: uid, defaults: defaults)
            return false
        }
        ScopeRecoveryPurgeMarker.clear(uid: uid, defaults: defaults)
        return true
    }

    /// The purge on a utility executor, as a teardown step: it throws while data of the lost scope stays, so the
    /// teardown report fails and the recovery does not rebuild.
    public static func purgeLocalAccountDataForScopeRecoveryOrThrow(
        uid: String, policy: ProtonDriveBackendPolicy, defaults: UserDefaults = .standard
    ) async throws {
        let purged = await Task.detached(priority: .utility) {
            purgeLocalAccountDataForScopeRecovery(uid: uid, policy: policy, defaults: defaults)
        }.value
        guard purged else { throw ScopeRecoveryPurgeIncompleteError() }
    }

    /// Runs the purge of an earlier scope recovery that did not finish, before the account opens any store. Does
    /// nothing for an account without a pending purge. Throws while data of the lost scope stays.
    public static func retryPendingScopeRecoveryPurge(
        uid: String, policy: ProtonDriveBackendPolicy, defaults: UserDefaults = .standard,
        videoCache: VideoByteRangeCache = .shared
    ) throws {
        guard ScopeRecoveryPurgeMarker.isPending(uid: uid, defaults: defaults) else { return }
        guard
            purgeLocalAccountDataForScopeRecovery(uid: uid, policy: policy, defaults: defaults, videoCache: videoCache)
        else {
            throw ScopeRecoveryPurgeIncompleteError()
        }
    }
}

/// What the library-open screen shows for a failure: the text under its title, empty when the screen has none, and
/// whether another attempt can help.
///
/// Only a cause that is proven fixed hides Try again: a session that Proton rejected (the person signs in again) and
/// a drive scope that is terminally lost (its own recovery runs). Every other cause keeps it: a network failure, a
/// rate limit, an unclear answer, a library that does not exist yet and may appear later. The text is the app's own
/// sentence where one exists; Proton is named only for the rejected session.
public struct LibraryOpenFailurePresentation: Equatable, Sendable {
    public let message: String
    public let isRetryable: Bool

    public init(for error: any Error) {
        if ProtonFailureClassifier.isUnauthorized(error) {
            message = LibraryLoadFailureMessage.rejectedSession
            isRetryable = false
        } else if error is any LibraryChangeTerminalError {
            message = ""
            isRetryable = false
        } else {
            message = LibraryLoadFailureMessage.message(for: error)
            isRetryable = true
        }
    }
}
