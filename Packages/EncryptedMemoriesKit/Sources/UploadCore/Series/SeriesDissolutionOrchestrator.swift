import Foundation
import PhotosCore

// MARK: - Seams

/// What the standalone copy of a source file keeps from it: the original filename, type and capture time, plus
/// Proton's encrypted metadata sections that do not identify the source asset. A series member, a related file of
/// the duplicates merge and the hidden original of the revert to original use it.
public struct SeriesMemberSource: Sendable, Equatable {
    public let filename: String
    public let mediaType: String
    public let captureTime: Date
    public let modificationDate: Date
    public let additionalMetadata: [PhotoUploadAdditionalMetadata]

    public init(
        filename: String,
        mediaType: String,
        captureTime: Date,
        modificationDate: Date,
        additionalMetadata: [PhotoUploadAdditionalMetadata]
    ) {
        self.filename = filename
        self.mediaType = mediaType
        self.captureTime = captureTime
        self.modificationDate = modificationDate
        self.additionalMetadata = additionalMetadata
    }

    /// `iOS.photos` identifies the source asset of the compound. The copy is a new photo without a source asset, so
    /// that section stays behind. The `EncryptedMemories.` sections describe the earlier photo, for example the
    /// uploads that it replaced, so they stay behind as well. Every other section travels unchanged.
    package static func leavesBehind(_ section: String) -> Bool {
        section == "iOS.photos" || section.hasPrefix("EncryptedMemories.")
    }
}

/// One album that contains a photo. `volumeID` tells an album of the own library from a shared album.
public struct SeriesAlbumReference: Sendable, Hashable, Codable {
    public let volumeID: String
    public let albumID: String

    public init(volumeID: String, albumID: String) {
        self.volumeID = volumeID
        self.albumID = albumID
    }
}

/// Remote library and favorite operations for saving and restoring standalone photos.
public protocol PhotoCarryOverRemote: Sendable {
    /// The account's own photos volume. A photo in any other volume belongs to a shared album.
    func ownPhotosVolumeID() async throws -> String
    /// The subset of `uids` that are active photos now: not trashed, not deleted, not drafts.
    func activeUIDs(among uids: [PhotoUID]) async throws -> Set<PhotoUID>
    /// The subset of `uids` that carry Proton's favorite tag now.
    func favoriteUIDs(among uids: [PhotoUID]) async throws -> Set<PhotoUID>
    /// Adds Proton's favorite tag to the photos. Fails when any photo does not confirm the tag.
    func markFavorite(_ uids: [PhotoUID]) async throws
}

extension PhotoCarryOverRemote {
    /// Gives `replacement` the favorite tag and the own albums of the photos in `earlier`, before they leave the
    /// library.
    public func carryOver(
        from earlier: [PhotoUID], to replacement: PhotoUID, ownVolumeID: String, albums: any SeriesAlbumCarryOver,
        favorites: Set<PhotoUID>
    ) async throws {
        guard !earlier.isEmpty else { return }
        if !favorites.contains(replacement), earlier.contains(where: favorites.contains) {
            try await markFavorite([replacement])
        }
        // Every album gets the add: a cached membership of `replacement` can be stale, and an existing membership
        // counts as success, so a retry adds nothing twice.
        for albumID in try await albums.ownAlbumIDs(containing: earlier, ownVolumeID: ownVolumeID) {
            try Task.checkCancellation()
            try await albums.addPhotos([replacement], toOwnAlbum: albumID)
        }
    }
}

/// Original files and current roles of the selected burst photos and their copies.
public protocol SeriesDissolutionRemote: OriginalFileProvider, PhotoCarryOverRemote {
    func source(for member: PhotoUID) async throws -> SeriesMemberSource
    /// The current state and main photo of each photo. A photo that the server no longer knows is absent.
    func memberRoles(of uids: [PhotoUID]) async throws -> [PhotoUID: RemoteLinkVisibility]
}

/// Reads the albums of a series photo and adds its standalone copies to the same albums.
public protocol SeriesAlbumCarryOver: Sendable {
    /// Every album that contains the photo now, shared albums included.
    func albums(containing uid: PhotoUID) async throws -> [SeriesAlbumReference]
    /// `albums(containing:)` for many photos with one read where the backend can. A photo in no album maps to an
    /// empty list.
    func albums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]]
    /// Adds the photos to an album of the account's own library. A shared album is never a valid target.
    /// Succeeds only when every photo is a member afterwards; an existing membership counts as success.
    func addPhotos(_ uids: [PhotoUID], toOwnAlbum albumID: String) async throws
    /// `albums(containing:)` read from the server, never from a cache: a write that follows needs the current state.
    func currentAlbums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]]
    /// The link ID of the cover photo of each album of the account's own library that has one, by album ID.
    func ownAlbumCovers() async throws -> [String: String]
    /// Makes `uid`, a member of the album, the cover of an album of the account's own library.
    func setCover(_ uid: PhotoUID, ofOwnAlbum albumID: String) async throws
}

extension SeriesAlbumCarryOver {
    /// Backends without a membership cache read the current state with every read.
    public func currentAlbums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]] {
        try await albums(containing: uids)
    }

    /// Backends without album covers report none.
    public func ownAlbumCovers() async throws -> [String: String] { [:] }
    public func setCover(_ uid: PhotoUID, ofOwnAlbum albumID: String) async throws {}

    public func albums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]] {
        var albumsByPhoto: [PhotoUID: [SeriesAlbumReference]] = [:]
        for uid in uids where albumsByPhoto[uid] == nil {
            try Task.checkCancellation()
            albumsByPhoto[uid] = try await albums(containing: uid)
        }
        return albumsByPhoto
    }

    /// The albums of the own library that contain any of the photos, each once, in first-seen order. Shared
    /// albums are skipped: their writes cannot address a foreign volume.
    public func ownAlbumIDs(containing uids: [PhotoUID], ownVolumeID: String) async throws -> [String] {
        let albumsByPhoto = try await ownAlbumIDsByPhoto(containing: uids, ownVolumeID: ownVolumeID)
        var albumIDs: [String] = []
        for uid in uids {
            for albumID in albumsByPhoto[uid] ?? [] where !albumIDs.contains(albumID) {
                albumIDs.append(albumID)
            }
        }
        return albumIDs
    }

    /// The albums of the own library that contain each photo, with one read. Shared albums are skipped.
    public func ownAlbumIDsByPhoto(
        containing uids: [PhotoUID], ownVolumeID: String
    ) async throws -> [PhotoUID: [String]] {
        try await albums(containing: uids).mapValues { albums in
            albums.filter { $0.volumeID == ownVolumeID }.map(\.albumID)
        }
    }
}

// MARK: - Errors and progress

public enum SeriesDissolutionError: LocalizedError, Equatable {
    /// The series is not in the account's own library (a shared album, or a foreign volume).
    case notOwnLibrary
    /// The library service is missing, for example because uploads are off or the session closed mid-flow.
    /// A retry cannot bring the service back, so no retry is offered.
    case libraryUnavailable
    /// The selection is empty or names a photo outside the series.
    case invalidSelection
    case alreadyRunning
    case blockedByForeignDraft(String)
    /// A confirmed copy was not active remotely even after a second copy attempt. The series is untouched.
    case copyNotConfirmed

    public var errorDescription: String? {
        switch self {
        case .notOwnLibrary: L10n.string("error.series_not_own_library")
        case .libraryUnavailable: L10n.string("error.series_library_unavailable")
        case .invalidSelection: L10n.string("error.series_invalid_selection")
        case .alreadyRunning: L10n.string("error.series_already_running")
        case .blockedByForeignDraft(let name): L10n.string("error.series_draft_blocked \(name)")
        case .copyNotConfirmed: L10n.string("error.series_copy_not_confirmed")
        }
    }
}

public struct SeriesDissolutionProgress: Sendable, Equatable {
    public let index: Int
    public let count: Int
    public let fraction: Double

    public init(index: Int, count: Int, fraction: Double) {
        self.index = index
        self.count = count
        self.fraction = min(1, max(0, fraction))
    }
}

/// Saves independent photos for the selected members and leaves the burst intact.
///
/// Every entry point runs inside the account's shutdown gate. Account teardown cancels and joins the running
/// operation before the sign-out purge, so no journal file or duplicate lookup outlives the account.
public actor SeriesDissolutionOrchestrator {
    private let remote: any SeriesDissolutionRemote
    private let albums: any SeriesAlbumCarryOver
    private let duplicateChecker: any UploadDuplicateChecking
    /// Shared copy helper, so the series copy path and the revert to original share one implementation.
    private let copier: RelatedPhotoCopier
    private let journalStore: any SeriesDissolutionJournalStore
    private let admission: JoinedShutdownGate
    private var running: Set<PhotoUID> = []

    public init(
        remote: any SeriesDissolutionRemote,
        albums: any SeriesAlbumCarryOver,
        uploader: any PhotoUploading,
        duplicateChecker: any UploadDuplicateChecking,
        journalStore: any SeriesDissolutionJournalStore,
        admission: JoinedShutdownGate,
        tempDirectory: URL,
        currentClientUID: String?
    ) {
        self.remote = remote
        self.albums = albums
        self.duplicateChecker = duplicateChecker
        self.copier = RelatedPhotoCopier(
            uploader: uploader,
            duplicateChecker: duplicateChecker,
            provider: remote,
            tempDirectory: tempDirectory,
            currentClientUID: currentClientUID
        )
        self.journalStore = journalStore
        self.admission = admission
    }

    /// True when the own-volume check confirms that the series lies completely in the account's own
    /// photos volume, or when the check cannot answer. Shared albums live in a foreign volume, and
    /// uploads address the own volume only. A failed volume read answers true,
    /// because it is no proof of a shared album; the real operation rechecks and reports the failure.
    public func canSaveFavorites(seriesUIDs: [PhotoUID]) async -> Bool {
        do {
            try await admission.withAdmission { [self] in try await self.assertOwnLibrary(seriesUIDs) }
            return true
        } catch is CancellationError {
            return false
        } catch SeriesDissolutionError.notOwnLibrary {
            return false
        } catch {
            return true
        }
    }

    /// Reuse confirmed copies on a retry and return the verified standalone photos in selection order.
    @discardableResult
    public func saveFavorites(
        seriesMainUID: PhotoUID,
        seriesUIDs: [PhotoUID],
        favoriteUIDs: [PhotoUID],
        onProgress: @escaping @Sendable (SeriesDissolutionProgress) -> Void = { _ in }
    ) async throws -> [PhotoUID] {
        try await admission.withAdmission { [self] in
            try await self.admittedSaveFavorites(
                seriesMainUID: seriesMainUID,
                seriesUIDs: seriesUIDs,
                favoriteUIDs: favoriteUIDs,
                onProgress: onProgress
            )
        }
    }

    /// Cancel an interrupted selection. Existing copies stay in the library.
    public func abandon(seriesMainUID: PhotoUID) async throws {
        try await admission.withAdmission { [self] in
            try await self.admittedAbandon(seriesMainUID: seriesMainUID)
        }
    }

    /// Only a previous version could record a pending move. It has no work to resume.
    public func discardPendingMoves(for main: PhotoUID? = nil) async throws {
        try await admission.withAdmission { [self] in
            try await self.discardOldChoices(for: main)
        }
    }

    private func discardOldChoices(for main: PhotoUID?) throws {
        if let main {
            if !running.contains(main) { _ = try selection(for: main) }
        } else {
            for saved in try journalStore.pendingJournals() where saved.phase == .trashingSeries {
                try Task.checkCancellation()
                if !running.contains(saved.seriesMainUID) {
                    _ = try selection(for: saved.seriesMainUID, matching: saved)
                }
            }
        }
    }

    /// The pending list can be older than a reopened selection at the same key.
    private func selection(
        for main: PhotoUID, matching saved: SeriesDissolutionJournal? = nil
    ) throws -> SeriesDissolutionJournal? {
        guard !running.contains(main) else { throw SeriesDissolutionError.alreadyRunning }
        guard let current = try journalStore.journal(forSeries: main) else { return nil }
        guard current.seriesMainUID == main else { throw SeriesDissolutionError.invalidSelection }
        if current.phase == .copyingFavorites { return current }
        if let saved, saved != current { return nil }
        try journalStore.remove(forSeries: main)
        return nil
    }

    /// Confirms that the series lies completely in the account's own photos volume. An empty series
    /// and a readable foreign volume throw `notOwnLibrary`. A failed volume read propagates, so a
    /// temporary read failure is never mistaken for a shared album.
    private func assertOwnLibrary(_ seriesUIDs: [PhotoUID]) async throws {
        guard !seriesUIDs.isEmpty else { throw SeriesDissolutionError.notOwnLibrary }
        let own = try await remote.ownPhotosVolumeID()
        guard !own.isEmpty, seriesUIDs.allSatisfy({ $0.volumeID == own }) else {
            throw SeriesDissolutionError.notOwnLibrary
        }
    }

    private func admittedSaveFavorites(
        seriesMainUID: PhotoUID,
        seriesUIDs: [PhotoUID],
        favoriteUIDs: [PhotoUID],
        onProgress: @escaping @Sendable (SeriesDissolutionProgress) -> Void
    ) async throws -> [PhotoUID] {
        let existing = try selection(for: seriesMainUID)
        // A retry keeps every photo that either attempt knew. The caller's list can be older than the journal.
        let membership = Self.union(existing?.seriesUIDs ?? [], seriesUIDs)
        guard !membership.isEmpty else { throw SeriesDissolutionError.notOwnLibrary }
        let series = Set(seriesUIDs)
        guard !favoriteUIDs.isEmpty, Set(favoriteUIDs).count == favoriteUIDs.count,
            series.contains(seriesMainUID), favoriteUIDs.allSatisfy(series.contains)
        else { throw SeriesDissolutionError.invalidSelection }

        var journal =
            existing.map { Self.merging(favoriteUIDs, membership: membership, into: $0) }
            ?? SeriesDissolutionJournal(
                seriesMainUID: seriesMainUID,
                seriesUIDs: membership,
                favorites: favoriteUIDs.map { .init(memberUID: $0) }
            )
        return try await run(&journal, replacing: existing, onProgress: onProgress)
    }

    private func admittedAbandon(seriesMainUID: PhotoUID) throws {
        if try selection(for: seriesMainUID) != nil { try journalStore.remove(forSeries: seriesMainUID) }
    }

    private func run(
        _ journal: inout SeriesDissolutionJournal, replacing saved: SeriesDissolutionJournal?,
        onProgress: @escaping @Sendable (SeriesDissolutionProgress) -> Void
    ) async throws -> [PhotoUID] {
        let mainUID = journal.seriesMainUID
        guard running.insert(mainUID).inserted else { throw SeriesDissolutionError.alreadyRunning }
        defer { running.remove(mainUID) }

        try await assertOwnLibrary(
            journal.seriesUIDs + [mainUID] + journal.favorites.map(\.memberUID)
                + journal.favorites.compactMap(\.copyUID))
        // The account check suspends. Never replace a different selection.
        guard try journalStore.journal(forSeries: mainUID) == saved else {
            throw SeriesDissolutionError.invalidSelection
        }
        try Task.checkCancellation()
        try journalStore.save(journal)
        let related = try await addServerMembers(to: &journal)
        try await copyPendingFavorites(&journal, related: related, onProgress: onProgress)
        var sources = try await verifiedSources(&journal, related: related)
        if sources == nil {
            try await copyPendingFavorites(&journal, related: related, onProgress: onProgress)
            sources = try await verifiedSources(&journal, related: related)
        }
        guard let sources else { throw SeriesDissolutionError.copyNotConfirmed }
        try await carryOverFavoriteAndAlbums(&journal, from: sources)
        let current = try await addServerMembers(to: &journal)
        guard try await verifiedSources(&journal, related: current) != nil else {
            throw SeriesDissolutionError.copyNotConfirmed
        }
        try Task.checkCancellation()
        guard try journalStore.journal(forSeries: mainUID) == journal else {
            throw SeriesDissolutionError.invalidSelection
        }
        try journalStore.remove(forSeries: mainUID)
        await duplicateChecker.invalidateCachedRemoteState()
        let count = journal.favorites.count
        onProgress(.init(index: count - 1, count: count, fraction: 1))
        return journal.favorites.compactMap(\.copyUID)
    }

    /// Reuse the confirmed work for members that remain selected. Dropped copies stay independent.
    private static func merging(
        _ favoriteUIDs: [PhotoUID],
        membership: [PhotoUID],
        into journal: SeriesDissolutionJournal
    ) -> SeriesDissolutionJournal {
        var merged = journal
        merged.seriesUIDs = membership
        let confirmed = Dictionary(
            journal.favorites.filter { $0.copyUID != nil }.map { ($0.memberUID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        merged.favorites = favoriteUIDs.map { confirmed[$0] ?? .init(memberUID: $0) }
        return merged
    }

    private static func union(_ first: [PhotoUID], _ second: [PhotoUID]) -> [PhotoUID] {
        var seen = Set<PhotoUID>()
        return (first + second).filter { seen.insert($0).inserted }
    }

    private func addServerMembers(to journal: inout SeriesDissolutionJournal) async throws -> Set<String> {
        let main = journal.seriesMainUID
        let related = try await duplicateChecker.relatedPhotoLinkIDs(ofMainLinkID: main.nodeID)
        let known = Set(journal.seriesUIDs.map(\.nodeID))
        let added = related.subtracting(known).sorted().map { PhotoUID(volumeID: main.volumeID, nodeID: $0) }
        if !added.isEmpty {
            journal.seriesUIDs += added
            try journalStore.save(journal)
        }
        return related
    }

    private func copyPendingFavorites(
        _ journal: inout SeriesDissolutionJournal, related: Set<String>,
        onProgress: @escaping @Sendable (SeriesDissolutionProgress) -> Void
    ) async throws {
        guard !journal.allFavoritesConfirmed else { return }
        let count = journal.favorites.count
        // A deleted favorite ends the save before any upload. A main photo outside the series never counts as a copy.
        let roots = try await currentSources(journal, related: related).sources.map(\.root)
        let seriesLinkIDs = Set(journal.seriesUIDs.map(\.nodeID) + roots)
        for index in journal.favorites.indices where journal.favorites[index].copyUID == nil {
            try Task.checkCancellation()
            let report: @Sendable (Double) -> Void = { itemFraction in
                onProgress(
                    .init(
                        index: index, count: count,
                        fraction: 0.9 * (Double(index) + min(1, max(0, itemFraction))) / Double(count)
                    ))
            }
            report(0)
            journal.favorites[index].copyUID = try await copy(
                journal.favorites[index].memberUID,
                seriesLinkIDs: seriesLinkIDs,
                onProgress: report
            )
            // Persist each confirmation on its own, so a crash repeats at most the favorite in flight.
            try journalStore.save(journal)
            report(1)
        }
    }

    private typealias Source = (source: PhotoUID, standalone: Bool, root: String)

    /// Reads where each favorite belongs now, and the roles of the favorites and of `copies`.
    private func currentSources(
        _ journal: SeriesDissolutionJournal, related: Set<String>, copies: [PhotoUID] = []
    ) async throws -> (sources: [Source], roles: [PhotoUID: RemoteLinkVisibility]) {
        let main = journal.seriesMainUID
        let selected = journal.favorites.map(\.memberUID)
        let roles = try await remote.memberRoles(of: Self.union(selected, copies))
        let omitted = Set((selected + copies).filter { roles[$0] == nil }.map(\.nodeID))
        if !omitted.isEmpty {
            let states = try await duplicateChecker.linkStateSnapshot(of: omitted.sorted())
            guard states.confirmsOmission(of: omitted) else { throw SeriesDissolutionError.copyNotConfirmed }
        }
        // A selected photo was deleted since. Another attempt cannot bring it back.
        guard
            selected.allSatisfy({
                roles[$0].map { $0.isActive || !$0.hasExplicitState || $0.isExplicitDraft } ?? false
            })
        else {
            throw SeriesDissolutionError.invalidSelection
        }
        let sources: [Source] = selected.map { member in
            guard member != main, let role = roles[member], role.hasExplicitPhotoState else {
                return (main, false, related.contains(member.nodeID) ? main.nodeID : member.nodeID)
            }
            guard let parent = role.mainPhotoLinkID else { return (member, true, member.nodeID) }
            return (PhotoUID(volumeID: main.volumeID, nodeID: parent), false, parent)
        }
        return (sources, roles)
    }

    /// An old checkpoint names a copy without proving its current bytes or role. Verify both ends before
    /// carrying tags or albums and again after the last write. A missing role keeps the burst's album rule.
    /// The file itself must still be verified under its current parent or as a standalone main.
    private func verifiedSources(
        _ journal: inout SeriesDissolutionJournal, related: Set<String>
    ) async throws -> [Source]? {
        let main = journal.seriesMainUID
        let copies = try journal.favorites.map(copyUID)
        guard copies.allSatisfy({ $0.volumeID == main.volumeID && !$0.nodeID.isEmpty }) else {
            throw SeriesDissolutionError.copyNotConfirmed
        }
        let members = Set(journal.seriesUIDs)
        let (sources, roles) = try await currentSources(journal, related: related, copies: copies)
        let roots = Set(sources.map(\.root))
        let mains = roots.union(copies.filter { roles[$0]?.rootCopyAnswer == .activeMain }.map(\.nodeID))
        let read = try await duplicateChecker.libraryCompounds(of: mains.sorted())
        var files: [String: (parent: String, hash: String)] = [:]
        for root in roots {
            guard let source = read[root]?.compound, source.main.linkID == root else {
                throw SeriesDissolutionError.copyNotConfirmed
            }
            for file in [source.main] + source.related {
                guard files.updateValue((root, file.contentHash), forKey: file.linkID) == nil else {
                    throw SeriesDissolutionError.copyNotConfirmed
                }
            }
        }
        for (index, favorite) in journal.favorites.enumerated() {
            guard let file = files[favorite.memberUID.nodeID], file.parent == sources[index].root, !file.hash.isEmpty
            else { throw SeriesDissolutionError.copyNotConfirmed }
            let copy = copies[index]
            let photo = read[copy.nodeID]?.compound
            switch RelatedPhotoCopyPolicy.standing(of: copy.nodeID, role: roles[copy], tags: photo?.tags) {
            case .independent:
                if !members.contains(copy), !roots.contains(copy.nodeID), photo?.main.contentHash == file.hash {
                    continue
                }
            case .dependent, .gone: break
            case .unknown: throw SeriesDissolutionError.copyNotConfirmed
            }
            journal.favorites[index] = .init(memberUID: favorite.memberUID)
        }
        if journal.allFavoritesConfirmed { return sources }
        try journalStore.save(journal)
        return nil
    }

    /// Each confirmed write is journaled. A retry preserves the copies and skips completed albums.
    private func carryOverFavoriteAndAlbums(
        _ journal: inout SeriesDissolutionJournal, from sources: [Source]
    ) async throws {
        try Task.checkCancellation()
        let mainUID = journal.seriesMainUID
        let favorites = try await remote.favoriteUIDs(among: journal.seriesUIDs)
        let untagged = journal.favorites.indices.filter { index in
            !journal.favorites[index].favoriteTagAdded
                && (favorites.contains(journal.favorites[index].memberUID)
                    || (!sources[index].standalone && favorites.contains(mainUID)))
        }
        if !untagged.isEmpty {
            try await remote.markFavorite(try untagged.map { try copyUID(of: journal.favorites[$0]) })
            for index in untagged { journal.favorites[index].favoriteTagAdded = true }
            try journalStore.save(journal)
        }

        let albumIDsBySource = try await CurrentAlbumCarryOver(base: albums).ownAlbumIDsByPhoto(
            containing: Self.union(sources.map(\.source), []), ownVolumeID: try await remote.ownPhotosVolumeID())
        var seenAlbumIDs = Set<String>()
        let ownAlbumIDs = sources.flatMap { albumIDsBySource[$0.source] ?? [] }
            .filter { seenAlbumIDs.insert($0).inserted }
        for albumID in ownAlbumIDs {
            try Task.checkCancellation()
            let missing = journal.favorites.indices.filter {
                albumIDsBySource[sources[$0].source]?.contains(albumID) == true
                    && !journal.favorites[$0].addedAlbumIDs.contains(albumID)
            }
            guard !missing.isEmpty else { continue }
            try await albums.addPhotos(
                try missing.map { try copyUID(of: journal.favorites[$0]) },
                toOwnAlbum: albumID
            )
            for index in missing { journal.favorites[index].addedAlbumIDs.append(albumID) }
            try journalStore.save(journal)
        }
    }

    private func copyUID(of favorite: SeriesDissolutionJournal.Favorite) throws -> PhotoUID {
        guard let copyUID = favorite.copyUID else { throw SeriesDissolutionError.copyNotConfirmed }
        return copyUID
    }

    /// Downloads the member's original bytes and makes them a standalone photo under the collision rule.
    /// The download takes the first half of the item's progress and the upload takes the second half.
    private func copy(
        _ member: PhotoUID,
        seriesLinkIDs: Set<String>,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> PhotoUID {
        let source = try await remote.source(for: member)
        do {
            return try await copier.makeStandaloneCopy(
                sourceUID: member,
                source: source,
                uploadName: ProtonPhotoNameCorrection.correctedName(for: source.filename),
                extraMetadata: [],
                sourceLinkID: member.nodeID,
                compoundLinkIDs: seriesLinkIDs,
                onProgress: onProgress
            )
        } catch UploadError.internalFailure(.copyRoleUnavailable) {
            throw SeriesDissolutionError.copyNotConfirmed
        } catch RelatedPhotoCopyError.blockedByForeignDraft(occupiedName: _, sourceFilename: let filename) {
            // The series message names the person's file, so it carries the source's filename, not the
            // corrected upload name (a corrected name can be a trimmed name or a placeholder).
            throw SeriesDissolutionError.blockedByForeignDraft(filename)
        }
    }
}

/// Reads album memberships fresh for a carry-over, so an album that the person added a photo to after an earlier read
/// still receives the photo that replaces it.
public struct CurrentAlbumCarryOver: SeriesAlbumCarryOver {
    let base: any SeriesAlbumCarryOver

    public init(base: any SeriesAlbumCarryOver) {
        self.base = base
    }

    public func albums(containing uid: PhotoUID) async throws -> [SeriesAlbumReference] {
        try await base.currentAlbums(containing: [uid])[uid] ?? []
    }

    public func albums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]] {
        try await base.currentAlbums(containing: uids)
    }

    public func currentAlbums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]] {
        try await base.currentAlbums(containing: uids)
    }

    public func addPhotos(_ uids: [PhotoUID], toOwnAlbum albumID: String) async throws {
        try await base.addPhotos(uids, toOwnAlbum: albumID)
    }

    public func ownAlbumCovers() async throws -> [String: String] { try await base.ownAlbumCovers() }

    public func setCover(_ uid: PhotoUID, ofOwnAlbum albumID: String) async throws {
        try await base.setCover(uid, ofOwnAlbum: albumID)
    }
}
