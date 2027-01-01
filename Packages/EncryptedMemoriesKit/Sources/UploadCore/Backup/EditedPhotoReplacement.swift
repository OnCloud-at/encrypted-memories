import Foundation
import PhotosCore

/// Verifies an edit or a local undo without moving earlier uploads. Only a previous build can have
/// left a pending move whose result still affects the backup journal.
public struct EditedPhotoReplacement: Sendable {
    public enum Outcome: Sendable, Equatable {
        case replaced(retiredAny: Bool)
        /// An earlier main still protects an original resource or the backup cannot verify its related files yet.
        case waiting
        case kept
        /// Earlier mains would wait, but the photo that replaces them left the library, for example because the
        /// person trashed it. Nothing replaces them, and the photo is not backed up.
        case replacementGone
    }

    let remote: any PhotoCarryOverRemote
    public let relations: any UploadDuplicateChecking
    public let identities: any UploadIdentityStore
    public let journal: any EditReplacementJournaling

    public init(
        remote: any PhotoCarryOverRemote,
        relations: any UploadDuplicateChecking,
        identities: any UploadIdentityStore,
        journal: any EditReplacementJournaling
    ) {
        self.remote = remote
        self.relations = relations
        self.identities = identities
        self.journal = journal
    }

    /// True when the new compound keeps the original in the backup: an unedited primary is the original itself,
    /// an edited one carries it as an original secondary.
    public static func holdsOriginal(
        editRevision: UploadBackupEditRevision,
        secondaries: [UploadSourceIdentity.Resource]
    ) -> Bool {
        if case .revision = editRevision { return true }
        let originals = ["originalPhoto", "originalVideo"]
        return secondaries.contains { $0.hasPhotoKitRole(in: originals) }
    }

    /// Each revision needs its own resources. A copy under an earlier upload cannot settle this one.
    public func isReplacing(_ source: UploadSourceIdentity) -> Bool {
        let entry = journal.entry(for: source)
        return !entry.allSuperseded.isEmpty || !(entry.gone ?? []).isEmpty
    }

    /// Only an edit or Undo can name earlier uploads as replaced. A named link must still leave the library
    /// before a reader counts it as replaced.
    public func replacesEarlierUploads(of source: UploadSourceIdentity, edited: Bool) -> Bool {
        journal.entry(for: source).replacesEarlierUploads(edited: edited)
    }

    /// Settle earlier links after the upload and tell the runner when its cached remote rows are stale.
    @discardableResult
    public func replaceSuperseded(
        of source: UploadSourceIdentity,
        with primary: PhotoUID,
        edited: Bool,
        holdsOriginal: Bool,
        originalSHA1Hex: Set<String> = [],
        companions: [UploadSourceIdentity] = []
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

        if !remoteTargets.isEmpty { await relations.invalidateCachedRemoteState() }
        var originals = Set<String>()
        for digest in originalSHA1Hex { originals.insert(try await relations.contentHash(forSHA1Hex: digest)) }

        func owns(_ row: UploadSourceIdentity) -> Bool {
            row.kind == source.kind && row.identifier == source.identifier
        }

        func verifiesOriginal(
            _ newer: UploadRemoteCompound, owners: [String: [UploadSourceIdentity]]
        ) -> Bool {
            // An unedited upload is itself the original. A rendered edit must still carry the original bytes.
            var hashes: Set<String> = edited ? originals : [newer.main.contentHash]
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
            let held = Set(([newer.main] + newer.related).map(\.contentHash))
            // The manifest can name a companion that left Proton after its upload.
            let holdsCompanions = companions.allSatisfy {
                !Self.isOriginal($0.resource, carriedByPrimary: true)
                    || identities.record(for: $0).map { held.contains($0.contentHash) } ?? false
            }
            return !hashes.isEmpty && hashes.isSubset(of: held) && holdsCompanions
        }

        func verifiedUpload(earlier id: String?) async throws -> UploadRemoteCompound? {
            let own = id.map { !remoteTargets.contains($0) && (entry.proven ?? []).contains($0) } ?? false
            let pair = try await relations.editCompounds(earlier: id, replacement: replacement.nodeID, own: own)
            guard let newer = pair[replacement.nodeID], newer.main.linkID == replacement.nodeID else { return nil }
            let newIDs = Set(newer.related.map(\.linkID))
            var previous: [UploadRemoteCompound.File] = []
            if let id {
                guard let earlier = pair[id], earlier.main.linkID == id else { return nil }
                previous = [earlier.main] + earlier.related
            }
            let links = Set(previous.map(\.linkID))
            guard links.isDisjoint(with: newIDs.union([replacement.nodeID])),
                let owners = identities.sources(withRemoteLinkIDs: links.union(newIDs), in: volumeID),
                verifiesOriginal(newer, owners: owners)
            else { return nil }
            for file in previous {
                for row in owners[file.linkID] ?? []
                where owns(row) && Self.isOriginal(row.resource, carriedByPrimary: !edited) {
                    if !holdsTwin(of: row, hash: file.contentHash, under: newer.related, owners: owners) { return nil }
                }
            }
            return newer
        }

        func currentLinks(_ ids: [String]) async throws -> [String: RemoteLinkVisibility]? {
            do {
                let links = try await relations.linkVisibility(batching: ids, requiresCompleteResponse: true)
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
            case .notFinal, .elsewhere: return .waiting
            }
        }

        var keeper: UploadRemoteCompound?
        for target in targets {
            let id = target.nodeID
            guard holdsOriginal else {
                unresolved = true
                continue
            }
            guard let before = try await currentLinks([id, replacement.nodeID]) else { return .waiting }
            if let outcome = checkKeeper(before) { return outcome }
            switch before[id]?.rootCopyAnswer {
            case .trashed, nil:
                // After a restart a missing predecessor cannot prove that the new backup holds the original.
                if keeper == nil {
                    guard let photo = try await verifiedUpload(earlier: nil) else { return .waiting }
                    keeper = photo
                }
                if let files = entry.retireIntent?[id] {
                    retired.insert(id)
                    related.formUnion(files)
                } else {
                    gone.insert(id)
                }
            case .notFinal, .elsewhere:
                unresolved = true
            case .activeMain:
                let photo: UploadRemoteCompound?
                do {
                    photo = try await verifiedUpload(earlier: id)
                } catch {
                    try UploadError.rethrowIfCancelled(error)
                    if UploadError.isTransientReadFailure(error) { throw error }
                    photo = nil
                }
                try Task.checkCancellation()
                if entry.retireIntent?[id] != nil { try journal.clearRetireIntent([id], for: source) }
                guard let photo else {
                    unresolved = true
                    continue
                }
                let children = Set(photo.related.map(\.linkID))
                guard keeper?.related.allSatisfy({ children.contains($0.linkID) }) ?? true else { return .waiting }
                keeper = photo
                kept.insert(id)
            }
        }
        let required = keeper?.related.map(\.linkID) ?? []
        guard let final = try await currentLinks([replacement.nodeID] + required) else { return .waiting }
        if let outcome = checkKeeper(final) { return outcome }
        if let keeper, !final.confirmsBackup(keeper) { return .waiting }
        try Task.checkCancellation()
        let trashedLinks = retired.union(gone).union(related).union(entry.retired)
        guard identities.forgetRemoteLinks(trashedLinks, of: source, in: volumeID) else {
            throw UploadError.internalFailure(.identityManifestNotUpdated)
        }
        try journal.settle(retired, related: related, trashed: true, for: source)
        try journal.settleGone(gone, for: source)
        try journal.settle(kept, related: [], trashed: false, for: source)
        if edited || !unresolved { try recordUpload(of: source, edited: edited) }
        if unresolved { return .waiting }
        return retired.isEmpty && gone.isEmpty ? .kept : .replaced(retiredAny: true)
    }

    private func recordUpload(of source: UploadSourceIdentity, edited: Bool) throws {
        guard source.kind == .photoLibraryAsset else { return }
        try journal.recordUpload(edited: edited, for: source)
    }

    /// Switching the Live effect changes the paired video's identity. Its twin must belong to this replacement.
    private func holdsTwin(
        of row: UploadSourceIdentity, hash: String, under files: [UploadRemoteCompound.File],
        owners: [String: [UploadSourceIdentity]]
    ) -> Bool {
        let plain = UploadSourceIdentity.Resource.photoKit(role: "pairedVideo", ordinal: 0)
        let twinResource: UploadSourceIdentity.Resource
        switch row.resource {
        case .livePairedVideo: twinResource = plain
        case plain: twinResource = .livePairedVideo
        default: return false
        }
        let twin = UploadSourceIdentity(kind: row.kind, identifier: row.identifier, resource: twinResource)
        return files.contains { $0.contentHash == hash && owners[$0.linkID]?.contains(twin) == true }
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
}
