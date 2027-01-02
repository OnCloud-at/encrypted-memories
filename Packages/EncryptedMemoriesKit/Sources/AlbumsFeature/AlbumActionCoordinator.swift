import AlbumCore
import Foundation
import MLSearchCore
import Observation
import PhotosCore
import UploadCore

public extension CollectionsCatalog {
    @MainActor init(
        albums: AlbumActionCoordinator?, search: MLSmartSearchSnapshot?, duplicates: ExactDuplicatesModel?,
        showsLibrary: Bool = false, showsMap: Bool = false
    ) {
        self.init(
            showsAlbums: albums?.showsAlbumsSection == true,
            showsSharedAlbums: albums?.showsSharedAlbumsSection == true,
            smartCollections: search?.smartCollections ?? [], offersSmartSearch: search?.canBeTurnedOn == true,
            duplicateCount: duplicates?.collectionBadge, showsPeople: search?.isEnabled == true,
            showsLibrary: showsLibrary, showsMap: showsMap)
    }
}

public struct AlbumActionFailure: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let title: String
    public let message: String

    public init(title: String, message: String) {
        self.title = title
        self.message = message
    }
}

public enum AlbumCreationOutcome: Sendable, Equatable {
    case completed(albumID: AlbumID)
    /// The album is visible and must not be created again. The selection stays active so the user
    /// can choose that album and retry only the membership operation.
    case albumCreatedNeedsMembershipRetry(albumID: AlbumID)
}

/// One shared state machine for create/list/add album interactions on macOS, iOS and iPadOS. Views
/// choose only the native presentation container; capability gating, serialization, truthful partial
/// success and refresh behavior live here once.
@MainActor
@Observable
public final class AlbumActionCoordinator {
    public static let membershipSelectionLimit = 20

    private let owned = AlbumList<AlbumSummary>()
    private let shared = AlbumList<SharedAlbumSummary>()
    public var albums: [AlbumSummary] { owned.albums }
    public var sharedAlbums: [SharedAlbumSummary] { shared.albums }
    public var isLoading: Bool { owned.isLoading }
    public var isLoadingShared: Bool { shared.isLoading }
    public var hasCompletedInitialAlbumLoad: Bool { owned.hasLoaded }
    public var hasCompletedInitialSharedAlbumLoad: Bool { shared.hasLoaded }
    public private(set) var isWorking = false
    public private(set) var leavingSharedAlbumIDs: Set<AlbumNodeIdentifier> = []
    public var loadFailure: AlbumFailurePresentation? { isLoading ? nil : owned.failure }
    public var sharedLoadFailure: AlbumFailurePresentation? { isLoadingShared ? nil : shared.failure }
    public var loadErrorMessage: String? { loadFailure?.message }
    /// Set while the last read of a list failed because the connection was lost.
    public var reconnect: ConnectionLossWait.PublishedFailure? { owned.reconnect }
    public var sharedReconnect: ConnectionLossWait.PublishedFailure? { shared.reconnect }
    public var sharedLoadErrorMessage: String? { sharedLoadFailure?.message }
    public var actionFailure: AlbumActionFailure?

    public var canCreate: Bool { repository.capabilities.canCreate }
    public var canAddPhotos: Bool { repository.capabilities.canAddPhotos }
    public var canListSharedWithMe: Bool { repository.capabilities.canListSharedWithMe }
    public var canLeaveSharedAlbum: Bool { repository.capabilities.canLeaveSharedAlbum }
    public var canReadMemberships: Bool { repository.capabilities.canReadMemberships }
    public var capabilities: AlbumCapabilities { repository.capabilities }

    /// Per-album shared permissions. Views must use this instead of evaluating roles themselves.
    public func permissions(for album: SharedAlbumSummary) -> SharedAlbumPermissions {
        repository.permissions(for: album)
    }

    public func presentation(for album: SharedAlbumSummary) -> SharedAlbumPresentation {
        SharedAlbumPresentation(album: album, permissions: permissions(for: album))
    }
    /// The album list shows its loading row while it has no albums and the first load runs, or a retry runs after a
    /// failed load. A reload of an empty list that loaded fine keeps showing the empty list instead of flickering.
    public var showsAlbumLoadingPlaceholder: Bool {
        albums.isEmpty && (!hasCompletedInitialAlbumLoad || isRetryingAlbumLoad)
    }
    /// A load runs again after a failed one, also while earlier albums stay in the list.
    public var isRetryingAlbumLoad: Bool { isLoading && lastAlbumLoadFailed }
    public var showsSharedAlbumLoadingPlaceholder: Bool {
        canListSharedWithMe && sharedAlbums.isEmpty
            && (!hasCompletedInitialSharedAlbumLoad || (isLoadingShared && lastSharedAlbumLoadFailed))
    }

    /// Collections has an Albums section while it holds something to open or use: an album, the way to create one, or the
    /// state of a load.
    public var showsAlbumsSection: Bool {
        canCreate || !albums.isEmpty || loadFailure != nil || showsAlbumLoadingPlaceholder
    }
    /// The first load stays silent, so the section does not flash in an account without shared albums.
    public var showsSharedAlbumsSection: Bool {
        canListSharedWithMe
            && (!sharedAlbums.isEmpty || sharedLoadFailure != nil || (isLoadingShared && lastSharedAlbumLoadFailed))
    }

    private let repository: AlbumsRepository
    private var lastAlbumLoadFailed: Bool { owned.failure != nil }
    private var lastSharedAlbumLoadFailed: Bool { shared.failure != nil }
    private var membershipSelection: [PhotoUID] = []
    private var membershipsByPhoto: [PhotoUID: Set<AlbumNodeIdentifier>] = [:]
    private var membershipSelectionIsCovered = false

    public init(repository: AlbumsRepository) {
        self.repository = repository
    }

    public func refresh() async {
        _ = await refreshCatalog(shared: false)
    }

    public func refreshSharedAlbums() async {
        _ = await refreshCatalog(shared: true)
    }

    /// A cancelled catalog read keeps the last published rows.
    public func refreshCatalog(
        shared: Bool, afterChange token: String? = nil, afterAdding addition: Addition? = nil, appearing: Bool = false
    ) async -> Bool {
        if shared {
            guard canListSharedWithMe else { return false }
            return await self.shared.refresh { try await repository.listSharedWithMeAlbums() }
        }
        // A monitor token can outlive the screen that last displayed these rows.
        if appearing { owned.invalidateProof() }
        if let revision = addition?.revision, revision == owned.lastAddition, !isWorking, !owned.isLoading {
            owned.lastAddition = nil
            return !Task.isCancelled
        }
        return await owned.refresh(afterChange: isWorking ? nil : token) { try await repository.listAlbums() }
    }

    /// Call after a direct write so the next refresh cannot join a pre-write snapshot.
    public func ownedAlbumsDidChange() {
        owned.supersedeRead()
    }

    public func leaveSharedAlbum(_ album: SharedAlbumSummary) async -> Bool {
        guard canLeaveSharedAlbum, !leavingSharedAlbumIDs.contains(album.node) else { return false }
        leavingSharedAlbumIDs.insert(album.node)
        actionFailure = nil
        defer { leavingSharedAlbumIDs.remove(album.node) }
        do {
            try await repository.leaveSharedAlbum(album.node)
            shared.supersedeRead()
            shared.albums.removeAll { $0.node == album.node }
            return true
        } catch {
            actionFailure = AlbumActionFailure(
                title: L10n.string("albums.leave_shared_failed_title"),
                message: Self.message(for: error)
            )
            return false
        }
    }

    /// Loads exact SDK memberships only for small interactive selections. Large selections keep the
    /// write path available but deliberately avoid one get-node request per photo.
    public func loadMemberships(for photoUIDs: [PhotoUID]) async {
        membershipSelection = photoUIDs.uniqued()
        membershipsByPhoto = [:]
        membershipSelectionIsCovered = false
        guard canReadMemberships,
            !membershipSelection.isEmpty,
            membershipSelection.count <= Self.membershipSelectionLimit
        else { return }
        do {
            membershipsByPhoto = try await repository.albumMemberships(for: membershipSelection)
            membershipSelectionIsCovered = true
        } catch {
            // Membership hints are an optimization. A failed read must not disable the established
            // write path; the picker simply omits checkmarks and submits the original selection.
        }
    }

    public func membershipState(for albumID: AlbumID) -> AlbumMembershipState? {
        guard membershipSelectionIsCovered, !membershipSelection.isEmpty else { return nil }
        let membershipCount = membershipSelection.reduce(into: 0) { count, uid in
            if membershipsByPhoto[uid]?.contains(where: { $0.nodeID == albumID }) == true {
                count += 1
            }
        }
        if membershipCount == 0 { return AlbumMembershipState.none }
        if membershipCount == membershipSelection.count { return .all }
        return .some
    }

    public func createAlbum(name: String, adding photoUIDs: [PhotoUID] = []) async -> AlbumCreationOutcome? {
        guard !isWorking else { return nil }
        owned.invalidateProof()
        isWorking = true
        actionFailure = nil
        defer { isWorking = false }
        do {
            let albumID = try await repository.createAlbum(name: name, adding: photoUIDs)
            await reloadAfterMutation()
            return .completed(albumID: albumID)
        } catch {
            if let albumError = error as? AlbumError,
                case .albumCreatedButPhotosNotAdded(let albumID, _, _, _) = albumError
            {
                await reloadAfterMutation()
                actionFailure = AlbumActionFailure(
                    title: L10n.string("albums.add_failed_title"),
                    message: Self.message(for: albumError)
                )
                return .albumCreatedNeedsMembershipRetry(albumID: albumID)
            }
            actionFailure = AlbumActionFailure(
                title: L10n.string(photoUIDs.isEmpty ? "albums.create_failed_title" : "albums.add_failed_title"),
                message: Self.message(for: error)
            )
            return nil
        }
    }

    public func add(_ photoUIDs: [PhotoUID], to albumID: AlbumID) async -> Bool {
        await addWithCatalog(photoUIDs, to: albumID) != nil
    }

    /// The caller can reuse the owned catalog only when this addition actually refreshed it.
    public struct Addition: Sendable {
        fileprivate let revision: UUID?
    }

    public func addWithCatalog(_ photoUIDs: [PhotoUID], to albumID: AlbumID) async -> Addition? {
        let uniqueUIDs = photoUIDs.uniqued()
        guard !uniqueUIDs.isEmpty, !isWorking else { return nil }
        let missingUIDs: [PhotoUID]
        if membershipSelectionIsCovered, Set(uniqueUIDs) == Set(membershipSelection) {
            missingUIDs = uniqueUIDs.filter {
                membershipsByPhoto[$0]?.contains(where: { $0.nodeID == albumID }) != true
            }
        } else {
            missingUIDs = uniqueUIDs
        }
        guard !missingUIDs.isEmpty else { return Addition(revision: nil) }
        owned.invalidateProof()
        isWorking = true
        actionFailure = nil
        defer { isWorking = false }
        do {
            try await repository.addPhotos(missingUIDs, to: albumID)
            for uid in missingUIDs {
                membershipsByPhoto[uid, default: []].insert(
                    AlbumNodeIdentifier(volumeID: uid.volumeID, nodeID: albumID)
                )
            }
            return Addition(revision: await reloadAfterMutation())
        } catch {
            actionFailure = AlbumActionFailure(
                title: L10n.string("albums.add_failed_title"),
                message: Self.message(for: error)
            )
            return nil
        }
    }

    public func clearActionFailure() {
        actionFailure = nil
    }

    @discardableResult
    private func reloadAfterMutation() async -> UUID? {
        let started = owned.generation
        do {
            let loaded = try await repository.listAlbums()
            try Task.checkCancellation()
            guard started == owned.generation else { return nil }
            ownedAlbumsDidChange()
            owned.albums = loaded
            owned.failure = nil
            owned.hasLoaded = true
            let revision = UUID()
            owned.lastAddition = revision
            return revision
        } catch {
            guard started == owned.generation else { return nil }
            // The write already succeeded. Keep the old list and let the owning screen's revision
            // refresh retry later instead of turning a successful mutation into a false failure.
            ownedAlbumsDidChange()
            if let failure = AlbumFailurePresentation.read(error) {
                owned.failure = failure
            }
            return nil
        }
    }

    private static func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

@MainActor
@Observable
private final class AlbumList<Album: Sendable> {
    /// Only a completed read can publish a list with a revision.
    private var published: (albums: [Album], token: String?) = ([], nil)

    var albums: [Album] {
        get { published.albums }
        set { published = (newValue, nil) }
    }

    var isLoading = false
    var hasLoaded = false
    /// A new failure state drops the armed retry; only a failed read arms one.
    var failure: AlbumFailurePresentation? { didSet { reconnect = nil } }
    var reconnect: ConnectionLossWait.PublishedFailure?

    private enum Resolution {
        case replace
        case finished(fresh: Bool, coveredToken: String? = nil)
    }

    @ObservationIgnored private var waiters: [CheckedContinuation<Resolution, Never>] = []
    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored var lastAddition: UUID?
    @ObservationIgnored private var readingToken: String?
    // Used only to identify the remote revision a running read can cover for its waiters.
    @ObservationIgnored private var lastKnownReadToken: String?

    func invalidateProof() {
        clearReusableProof()
        lastKnownReadToken = nil
    }

    private func clearReusableProof() {
        if published.token != nil { published.token = nil }
        readingToken = nil
    }

    /// A mutation owns the new rows or reload error, even if a previous read is still returning.
    func supersedeRead() {
        invalidateProof()
        lastAddition = nil
        generation &+= 1
        finish(.finished(fresh: false))
    }

    func refresh(afterChange token: String? = nil, _ read: () async throws -> [Album]) async -> Bool {
        guard !Task.isCancelled else { return false }
        if !isLoading, LibraryChangeMonitorSeedPolicy.onlyLocalChange(from: published.token, to: token) {
            return true
        }
        if token == nil { clearReusableProof() }
        lastAddition = nil
        let started = generation
        let replacing = isLoading
        if replacing {
            let resolution = await withCheckedContinuation { waiters.append($0) }
            guard started == generation else { return false }
            if case .finished(let fresh, let coveredToken) = resolution {
                guard fresh, !Task.isCancelled else { return false }
                let knownToken = published.token ?? coveredToken
                if let token, knownToken != token,
                    !LibraryChangeMonitorSeedPolicy.onlyLocalChange(from: knownToken, to: token)
                {
                    return await refresh(afterChange: token, read)
                }
                return true
            }
            guard !Task.isCancelled else {
                finish(.replace)
                return false
            }
        }
        readingToken = replacing ? nil : token
        if let token { lastKnownReadToken = token }
        let coveredToken = lastKnownReadToken
        isLoading = true
        let restoration = ConnectionLossWait.shared.restorationToken()
        do {
            let loaded = try await read()
            guard started == generation else { return false }
            try Task.checkCancellation()
            published = (loaded, readingToken)
            readingToken = nil
            failure = nil
        } catch {
            guard started == generation else { return false }
            invalidateProof()
            let armed = ConnectionLossWait.PublishedFailure(after: restoration, error: error, source: nil)
            guard let error = AlbumFailurePresentation.read(error) else {
                finish(replacing ? .finished(fresh: false) : .replace)
                return false
            }
            failure = error
            reconnect = armed
        }
        hasLoaded = true
        finish(.finished(fresh: failure == nil, coveredToken: coveredToken))
        return failure == nil
    }

    private func finish(_ resolution: Resolution) {
        // Keep ownership reserved until one live waiter takes over. The others join its result.
        if case .replace = resolution, !waiters.isEmpty {
            waiters.removeFirst().resume(returning: .replace)
            return
        }
        isLoading = false
        for waiter in waiters { waiter.resume(returning: resolution) }
        waiters.removeAll()
    }
}
