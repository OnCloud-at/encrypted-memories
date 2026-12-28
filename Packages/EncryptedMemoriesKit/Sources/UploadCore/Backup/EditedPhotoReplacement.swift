import Foundation
import PhotosCore

/// Remote reads and writes that replace an earlier upload with the edited photo. The backend implements it.
public protocol EditReplacementRemote: PhotoCarryOverRemote {
    /// Moves the photos that an edit replaced to the Proton trash, where the person can restore them. This is no
    /// deletion by the person. Refuses while `feature` is switched off.
    func trashReplaced(
        _ uids: [PhotoUID], for feature: AppFeatureID, beforeSend: @escaping @Sendable () throws -> Void) async throws
}

/// The backup calls this after uploading the new photo and its files. Only a fresh proof can authorize
/// moving an earlier photo. Its favorite, albums and original must survive, and no other source may need
/// it. An adopted duplicate without a proven identity needs a distinct twin for every file.
public struct EditedPhotoReplacement: Sendable {
    public enum Outcome: Sendable, Equatable {
        case replaced(retiredAny: Bool)
        /// An earlier main still protects an original resource or the backup cannot verify its related files yet.
        case waiting
        case paused
        case kept
        /// Earlier mains would wait, but the photo that replaces them left the library, for example because the
        /// person trashed it. Nothing replaces them, and the photo is not backed up.
        case replacementGone
    }

    let remote: any EditReplacementRemote
    let albums: any SeriesAlbumCarryOver
    public let relations: any UploadDuplicateChecking
    public let identities: any UploadIdentityStore
    public let journal: any EditReplacementJournaling
    let features: AppFeaturePolicy

    public init(
        remote: any EditReplacementRemote,
        albums: any SeriesAlbumCarryOver,
        relations: any UploadDuplicateChecking,
        identities: any UploadIdentityStore,
        journal: any EditReplacementJournaling,
        features: AppFeaturePolicy = .production
    ) {
        self.features = features
        self.remote = remote
        self.albums = albums
        self.relations = relations
        self.identities = identities
        self.journal = journal
    }

    /// True when the new compound keeps the original in the backup: an unedited primary is the original itself,
    /// an edited one carries it as an original secondary. Only then may the earlier photo leave.
    public static func holdsOriginal(
        editRevision: UploadBackupEditRevision,
        secondaries: [UploadSourceIdentity.Resource]
    ) -> Bool {
        if case .revision = editRevision { return true }
        let originals = ["originalPhoto", "originalVideo"]
        return secondaries.contains { $0.hasPhotoKitRole(in: originals) }
    }

    /// True while an edit of `source` waits to replace its earlier upload, or while a gone earlier photo of it can be
    /// in the library. Its secondaries must then upload under the edited photo: their earlier copies move to the trash
    /// with the earlier photo, or belong to the person's photo that the backup never touches.
    public func isReplacing(_ source: UploadSourceIdentity) -> Bool {
        let entry = journal.entry(for: source)
        return !entry.allSuperseded.isEmpty || !(entry.gone ?? []).isEmpty
    }

    /// Only an edit or Undo can name earlier uploads as replaced. A named link must still leave the library
    /// before a reader counts it as replaced.
    public func replacesEarlierUploads(of source: UploadSourceIdentity, edited: Bool) -> Bool {
        journal.entry(for: source).replacesEarlierUploads(edited: edited)
    }

    /// Reports whether earlier photos left, still wait for original resources, or stay for good. Cached duplicate
    /// rows are stale after retirement. The backup calls this after each upload of a photo.
    @discardableResult
    public func replaceSuperseded(
        of source: UploadSourceIdentity,
        with primary: PhotoUID,
        edited: Bool,
        holdsOriginal: Bool,
        externalIdentifier: String? = nil,
        localEditTime: Date? = nil,
        localCreationDate: Date? = nil,
        externalIdentifierIsUnique: Bool = false,
        originalSHA1Hex: Set<String> = []
    ) async throws -> Outcome {
        var entry = journal.entry(for: source)
        guard !entry.allSuperseded.isEmpty else {
            try recordUpload(of: source, edited: edited)
            return .kept
        }
        let volumeID = try await remote.ownPhotosVolumeID()
        let replacement = primary.inVolume(volumeID)
        guard !volumeID.isEmpty, replacement.volumeID == volumeID else {
            throw SeriesDissolutionError.notOwnLibrary
        }
        try journal.excludeForeignTargets(&entry, in: volumeID, for: source)
        let remoteTargets = Set(entry.remoteSuperseded ?? [])
        let protected = Set(entry.gone ?? []).union([replacement.nodeID])
        let replaces = entry.replacesEarlierUploads(edited: edited)
        let targets = entry.allSuperseded.map { $0.inVolume(volumeID) }.filter {
            replaces && !protected.contains($0.nodeID)
        }
        var kept = Set(entry.allSuperseded.map(\.nodeID)).subtracting(targets.map(\.nodeID))
        var gone = Set<String>()
        var retired = Set<String>()
        var related = Set<String>()
        var unresolved = false
        var pauseAtSend = false
        var paused: Bool { pauseAtSend || features.switchAvailability(of: .editReplacement) != .available }
        var waiting: Outcome { paused ? .paused : .waiting }

        // Visibility must be current even when only reconciling earlier moves.
        if !remoteTargets.isEmpty { await relations.invalidateCachedRemoteState() }
        var originals: Set<String>?

        func proof(_ id: String) async throws -> Decision {
            let fromIndex = remoteTargets.contains(id)
            let own = !fromIndex && (entry.proven ?? []).contains(id)
            let pair = try await relations.editCompounds(earlier: id, replacement: replacement.nodeID, own: own)
            guard let earlier = pair[id], let newer = pair[replacement.nodeID] else { return .unresolved }
            let links = Set(earlier.related.map(\.linkID)).union([id])
            let newIDs = Set(newer.related.map(\.linkID))
            guard links.isDisjoint(with: newIDs.union([replacement.nodeID])),
                let owners = identities.sources(withRemoteLinkIDs: links.union(newIDs), in: volumeID)
            else { return .unresolved }
            func owns(_ row: UploadSourceIdentity) -> Bool {
                row.kind == source.kind && row.identifier == source.identifier
            }
            // An unedited upload is itself the original. A rendered edit must still carry the original bytes.
            var hashes: Set<String> = edited ? originals ?? [] : [newer.main.contentHash]
            if edited && hashes.isEmpty {
                for file in newer.related {
                    for row in owners[file.linkID] ?? []
                    where owns(row)
                        && row.resource.hasPhotoKitRole(in: ["originalPhoto", "originalVideo"])
                    {
                        if identities.record(for: row)?.contentHash == file.contentHash {
                            hashes.insert(file.contentHash)
                        }
                    }
                }
            }
            guard !hashes.isEmpty, hashes.isSubset(of: Set(([newer.main] + newer.related).map(\.contentHash))) else {
                return .unresolved
            }
            if fromIndex {
                guard externalIdentifierIsUnique, let identifier = externalIdentifier, let date = localCreationDate,
                    let remoteID = earlier.externalIdentifier, let capture = earlier.captureDate
                else { return .unresolved }
                guard remoteID == identifier,
                    UploadRemoteReplacementSafety.isSameCaptureSecond(remote: capture, local: date)
                else { return .keep }
                let lineage = try await relations.replacedLinkIDs(ofReplacingMain: id)
                let heads = try await relations.activeMainLinkIDs(forExternalIdentifier: identifier)
                let successors = try await relations.replacingMainLinkIDs(ofReplacedLink: id)
                guard lineage.complete, heads.complete, successors.complete else { return .unresolved }
                guard heads.links.union(successors.links).subtracting([replacement.nodeID]) == [id],
                    UploadRemoteReplacementSafety.isNewerVersion(
                        localDate: localEditTime, remoteDate: earlier.modificationDate)
                else { return .keep }
            }
            if identities.isNeededElsewhere(links, except: { row, _ in owns(row) }, sources: { owners[$0] }) {
                return .keep
            }
            for link in links {
                for row in owners[link] ?? [] where Self.isOriginal(row.resource, carriedByPrimary: !edited) {
                    if !holdsTwin(of: row, under: newIDs, owners: owners) { return .unresolved }
                }
            }

            let safe =
                own || fromIndex
                ? UploadRemoteReplacementSafety.preserves(
                    earlier, with: newer, originalHashes: hashes, owners: owners, owns: owns, undo: !edited, own: own)
                : UploadRemoteReplacementSafety.keepsEveryFile(of: earlier, under: newer)
            return safe ? .move(earlier, newer) : .keep
        }

        func currentLinks(_ ids: [String]) async throws -> [String: RemoteLinkVisibility]? {
            do {
                let links = try await relations.linkVisibility(of: ids)
                let missing = ids.filter { links[$0] == nil }
                if !missing.isEmpty {
                    let read = try await relations.linkStateSnapshot(of: missing)
                    guard read.confirmsOmission(of: missing) else { return nil }
                }
                try Task.checkCancellation()
                return links
            } catch {
                try UploadError.rethrowIfCancelled(error)
                return nil
            }
        }

        func checkKeeper(_ links: [String: RemoteLinkVisibility]) -> Outcome? {
            switch links[replacement.nodeID]?.rootCopyAnswer {
            case .activeMain: return nil
            case .trashed, nil: return .replacementGone
            case .notFinal, .elsewhere: return waiting
            }
        }

        let current = CurrentAlbumCarryOver(base: albums)
        var knownFavorites: Set<PhotoUID>?
        for target in targets {
            let id = target.nodeID
            let pair = [target, replacement]
            let ids = pair.map(\.nodeID)
            guard let before = try await currentLinks(ids) else {
                if !paused { return .waiting }
                unresolved = true
                continue
            }
            if let outcome = checkKeeper(before) { return outcome }
            switch before[id]?.rootCopyAnswer {
            case .trashed, nil:
                if let files = entry.retireIntent?[id] {
                    retired.insert(id)
                    related.formUnion(files)
                } else if holdsOriginal {
                    gone.insert(id)
                } else {
                    unresolved = true
                }
                continue
            case .notFinal, .elsewhere:
                unresolved = true
                continue
            case .activeMain: break
            }
            guard holdsOriginal, !paused else {
                unresolved = true
                continue
            }
            if originals == nil {
                var hashes = Set<String>()
                for digest in originalSHA1Hex { hashes.insert(try await relations.contentHash(forSHA1Hex: digest)) }
                originals = hashes
            }
            func covered(_ favorites: Set<PhotoUID>) async throws -> Bool {
                let memberships = try await current.ownAlbumIDsByPhoto(containing: pair, ownVolumeID: volumeID)
                return (!favorites.contains(target) || favorites.contains(replacement))
                    && Set(memberships[replacement] ?? []).isSuperset(of: memberships[target] ?? [])
            }
            let decision: Decision
            do {
                let favorites: Set<PhotoUID>
                if let knownFavorites {
                    favorites = knownFavorites
                } else {
                    favorites = try await remote.favoriteUIDs(among: targets + [replacement])
                }
                knownFavorites = favorites
                let ready = try await covered(favorites)
                let first = try await proof(id)
                // Never transfer metadata from a photo we must keep. Any write expires the first proof.
                if !ready, case .move = first {
                    knownFavorites = nil
                    try await remote.carryOver(
                        from: [target], to: replacement, ownVolumeID: volumeID, albums: current, favorites: favorites)
                    decision = try await covered(remote.favoriteUIDs(among: pair)) ? try await proof(id) : .unresolved
                } else {
                    decision = first
                }
            } catch {
                try UploadError.rethrowIfCancelled(error)
                if case UploadError.retryableBackend = error { throw error }
                if BackupSyncRunner.isTransientNetwork(error) { throw error }
                decision = .unresolved
            }
            try Task.checkCancellation()
            guard !paused else {
                unresolved = true
                continue
            }
            switch decision {
            case .keep: kept.insert(id)
            case .unresolved:
                try journal.clearRetireIntent([id], for: source)
                unresolved = true
            case .move(let earlier, let newer):
                guard let latest = try await currentLinks(ids) else { return waiting }
                if let outcome = checkKeeper(latest) { return outcome }
                guard latest[id]?.rootCopyAnswer == .activeMain,
                    latest[replacement.nodeID]?.relatedPhotoLinkIDs.map({ $0 == newer.allRelatedLinkIDs }) ?? true,
                    latest[id]?.relatedPhotoLinkIDs.map({ $0 == earlier.allRelatedLinkIDs }) ?? true
                else { return waiting }
                try Task.checkCancellation()
                let files = earlier.related.map(\.linkID).sorted()
                knownFavorites = nil
                do {
                    try await remote.trashReplaced([target], for: .editReplacement) {
                        try journal.prepareToRetire([id: files], for: source)
                    }
                } catch is AppFeatureOffError {
                    unresolved = true
                    pauseAtSend = true
                    continue
                }
                retired.insert(id)
                related.formUnion(files)
            }
        }
        guard let final = try await currentLinks([replacement.nodeID]) else { return waiting }
        if let outcome = checkKeeper(final) { return outcome }
        try Task.checkCancellation()
        let trashedLinks = retired.union(gone).union(related).union(entry.retired)
        guard identities.forgetRemoteLinks(trashedLinks, of: source, in: volumeID) else {
            throw UploadError.internalFailure(.identityManifestNotUpdated)
        }
        try journal.settle(retired, related: related, trashed: true, for: source)
        try journal.settleGone(gone, for: source)
        try journal.settle(kept, related: [], trashed: false, for: source)
        if edited || !unresolved { try recordUpload(of: source, edited: edited) }
        if unresolved { return waiting }
        return retired.isEmpty && gone.isEmpty ? .kept : .replaced(retiredAny: true)
    }

    private enum Decision {
        case move(UploadRemoteCompound, UploadRemoteCompound)
        case keep
        case unresolved
    }

    private func recordUpload(of source: UploadSourceIdentity, edited: Bool) throws {
        guard source.kind == .photoLibraryAsset else { return }
        try journal.recordUpload(edited: edited, for: source)
    }

    /// Switching the Live effect changes the paired video's identity. Its twin must belong to this replacement.
    private func holdsTwin(
        of row: UploadSourceIdentity, under links: Set<String>, owners: [String: [UploadSourceIdentity]]
    ) -> Bool {
        let plain = UploadSourceIdentity.Resource.photoKit(role: "pairedVideo", ordinal: 0)
        let twinResource: UploadSourceIdentity.Resource
        switch row.resource {
        case .livePairedVideo: twinResource = plain
        case plain: twinResource = .livePairedVideo
        default: return false
        }
        let twin = UploadSourceIdentity(kind: row.kind, identifier: row.identifier, resource: twinResource)
        return links.contains { owners[$0]?.contains(twin) == true }
    }

    /// The resources that Photos keeps unchanged through an edit: the original photo or video, a RAW alternate,
    /// and the paired video of a Live Photo.
    static func isOriginal(_ resource: UploadSourceIdentity.Resource, carriedByPrimary: Bool) -> Bool {
        if resource == .livePairedVideo { return true }
        let roles = ["alternatePhoto", "pairedVideo"] + (carriedByPrimary ? [] : ["originalPhoto", "originalVideo"])
        return resource.hasPhotoKitRole(in: roles)
    }
}

/// Conservative ordering for remote heads. Multiple heads need a later resolution flow.
enum UploadRemoteReplacementSafety {
    static func isNewerVersion(localDate: Date?, remoteDate: Date?) -> Bool {
        guard let localDate, let remoteDate else { return false }
        return localDate > remoteDate
    }

    /// The server stores the capture time in whole seconds, so a PhotoKit date matches by its second.
    static func isSameCaptureSecond(remote: Date?, local: Date) -> Bool {
        guard let remote else { return false }
        return remote.timeIntervalSince1970.rounded(.down) == local.timeIntervalSince1970.rounded(.down)
    }

    static func hasAnchor(_ compound: UploadRemoteCompound, originalHashes: Set<String>) -> Bool {
        ([compound.main] + compound.related).contains { originalHashes.contains($0.contentHash) }
    }

    static func preserves(
        _ target: UploadRemoteCompound, with replacement: UploadRemoteCompound, originalHashes: Set<String>,
        owners: [String: [UploadSourceIdentity]], owns: (UploadSourceIdentity) -> Bool, undo: Bool, own: Bool
    ) -> Bool {
        guard hasAnchor(target, originalHashes: originalHashes) else { return false }
        let wasEdit = !originalHashes.contains(target.main.contentHash)
        let files = [replacement.main] + replacement.related
        var used: Set<String> = []
        for file in target.related {
            if contentTwin(of: file, among: files, used: &used) != nil { continue }
            // Undo deliberately removes the adjustment recipe of this edit, never an unknown attachment.
            if undo && wasEdit && owners[file.linkID]?.contains(where: { owns($0) && isEditRole($0.resource) }) == true
            {
                continue
            }
            guard wasEdit, !files.contains(where: { $0.contentHash == file.contentHash }) else { return false }
            let derived = replacement.related.filter { candidate in
                candidate.nameHash == file.nameHash && candidate.mimeType == file.mimeType
                    && owners[candidate.linkID]?.contains {
                        owns($0) && (isEditRole($0.resource) || (own && $0.resource.hasPhotoKitRole(in: ["other"])))
                    } == true
            }
            guard derived.count == 1, let match = derived.first, used.insert(match.linkID).inserted else {
                return false
            }
        }
        return wasEdit || contentTwin(of: target.main, among: files, used: &used) != nil
    }

    /// The first file of `files` with the content of `file` that no earlier file took. It counts as taken afterwards,
    /// so two related files never share one twin.
    static func contentTwin(
        of file: UploadRemoteCompound.File, among files: [UploadRemoteCompound.File], used: inout Set<String>
    ) -> UploadRemoteCompound.File? {
        guard let twin = files.first(where: { $0.contentHash == file.contentHash && !used.contains($0.linkID) })
        else { return nil }
        used.insert(twin.linkID)
        return twin
    }

    /// The twin under `kept` of every related file of `duplicate`, by link. Nil when a related file has no twin:
    /// the trash of `duplicate` would take its only copy along.
    static func relatedTwins(
        of duplicate: UploadRemoteCompound, under kept: UploadRemoteCompound
    ) -> [String: UploadRemoteCompound.File]? {
        var used: Set<String> = []
        var twins: [String: UploadRemoteCompound.File] = [:]
        for file in duplicate.related {
            guard let twin = contentTwin(of: file, among: kept.related, used: &used) else { return nil }
            twins[file.linkID] = twin
        }
        return twins
    }

    /// True when the trash of `target` loses no file: each related file and the main file of `target` has its own
    /// twin under `replacement`.
    static func keepsEveryFile(of target: UploadRemoteCompound, under replacement: UploadRemoteCompound) -> Bool {
        guard let twins = relatedTwins(of: target, under: replacement) else { return false }
        var used = Set(twins.values.map(\.linkID))
        return contentTwin(of: target.main, among: [replacement.main] + replacement.related, used: &used) != nil
    }

    static func isEditRole(_ resource: UploadSourceIdentity.Resource) -> Bool {
        let roles = [
            "adjustmentData", "adjustmentBasePhoto", "adjustmentBaseVideo", "adjustmentBasePairedVideo",
            "fullSizePhoto", "fullSizeVideo", "fullSizePairedVideo",
        ]
        return resource.hasPhotoKitRole(in: roles)
    }
}
