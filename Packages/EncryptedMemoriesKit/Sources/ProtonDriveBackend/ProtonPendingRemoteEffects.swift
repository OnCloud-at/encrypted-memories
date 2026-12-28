import AlbumCore
import Foundation
import PhotosCore
import ProtonAuth
import UploadCore

/// Applies pending-grid decisions to Proton: trash and restore of photos whose upload raced a delete, and
/// favorites or album adds that waited for an upload.
public struct ProtonPendingRemoteEffects: PendingRemoteEffects {
    private let trashProvider: (any TrashProvider)?
    private let favorites: (any FavoritesProvider)?
    private let albums: AlbumsRepository

    public init(facade: ProtonClientFacade) {
        self.init(
            trashProvider: facade.backend as? any TrashProvider, favorites: facade.backend as? any FavoritesProvider,
            albums: facade.albums)
    }

    init(trashProvider: (any TrashProvider)?, favorites: (any FavoritesProvider)?, albums: AlbumsRepository) {
        self.trashProvider = trashProvider
        self.favorites = favorites
        self.albums = albums
    }

    public func trash(_ uids: [PhotoUID]) async -> PendingBatchEffectResult {
        await runOwnBatch(uids) { provider, photos in
            if let bridge = provider as? DriveSDKBridge {
                try await bridge.trashPending(photos)
            } else {
                try await provider.trash(photos)
            }
        }
    }

    public func restore(_ uids: [PhotoUID]) async -> PendingBatchEffectResult {
        await runOwnBatch(uids) { try await $0.restore($1) }
    }

    /// A pending trash or its later restore can outlive the photos volume. Settle only known foreign IDs locally.
    private func runOwnBatch(
        _ uids: [PhotoUID], _ operation: (any TrashProvider, [PhotoUID]) async throws -> Void
    ) async -> PendingBatchEffectResult {
        guard let trashProvider, let remote = trashProvider as? any PhotoCarryOverRemote,
            let volume = try? await remote.ownPhotosVolumeID(), !volume.isEmpty
        else { return .refused(uids) }
        let own = uids.filter { $0.inVolume(volume).volumeID == volume }
        guard !own.isEmpty else { return .done }
        return await Self.runBatch(own) { try await operation(trashProvider, own.map { $0.inVolume(volume) }) }
    }

    public func setFavorite(_ uid: PhotoUID, favorite: Bool) async -> PendingEffectResult {
        guard let favorites else { return .retry }
        return await Self.run { try await favorites.setFavorites([uid], favorite) }
    }

    public func addToAlbum(_ uid: PhotoUID, albumID: String) async -> PendingEffectResult {
        await Self.run { try await albums.addPhotos([uid], to: albumID) }
    }

    static func run(_ operation: () async throws -> Void) async -> PendingEffectResult {
        do {
            try await operation()
            return .done
        } catch {
            return classify(error)
        }
    }

    /// A batch settles each photo on its own: only photos that Proton did not answer, or that were never sent, try
    /// again. Confirmed and refused photos are done.
    static func runBatch(_ uids: [PhotoUID], _ operation: () async throws -> Void) async -> PendingBatchEffectResult {
        do {
            try await operation()
            return .done
        } catch let error as DriveBatchActionError {
            return PendingBatchEffectResult(retry: Set(uids.filter { error.retryableLinkIDs.contains($0.nodeID) }))
        } catch  where requestDidNotApply(error) {
            return .refused(uids)
        } catch {
            return classify(error) == .retry ? .retrying(uids) : .done
        }
    }

    /// A transport error permits another move only when the request provably never started.
    /// A failed preflight or an explicit refusal of the whole request also rules out a move.
    private static func requestDidNotApply(_ error: any Error) -> Bool {
        if error is AppFeatureOffError { return true }
        if case .apiError(let code, _)? = error as? ProtonAuthError {
            return [423, 425, 429, 503].contains(code)
        }
        if case .retryableBackend(401, _)? = error as? UploadError { return true }
        if case .noPhotosShare? = error as? DriveBridgeError { return true }
        if case ConnectionLossWait.WriteFailure.neverStarted = error { return true }
        return error as? UploadError == TrashedSeriesRestoreJournal.unavailable
    }

    /// Transport errors and the statuses that `ProtonFailureClassifier.httpStatus` calls temporary retry, as do
    /// unknown errors and batch answers without a status for every photo. Proton's per-item rejection of a batch
    /// (for example a photo already in or out of the trash) and every other 4xx answer are final.
    static func classify(_ error: any Error) -> PendingEffectResult {
        if let batch = error as? DriveBatchActionError {
            return batch.retryableLinkIDs.isEmpty ? .permanentFailure : .retry
        }
        return ProtonFailureClassifier.isFinal(error) ? .permanentFailure : .retry
    }
}
