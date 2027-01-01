import CryptoKit
import Foundation
import PhotosCore
import ProtonAuth
import ProtonDriveSDK
import UploadCore

// MARK: - HMAC

/// The Proton photo identity HMAC: HMAC-SHA256 over the message's UTF-8 bytes, keyed with the
/// decrypted photos-root hash key, lowercase hex - byte-identical to the reference clients
/// (CommonCrypto there, CryptoKit here; the algorithm is the same).
enum ProtonPhotoHMAC {
    static func hex(message: String, key: Data) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key))
        return mac.lowercaseHexString
    }
}

// MARK: - Duplicate service

/// The SDK's batch duplicate query, the only SDK call of the duplicate service.
protocol SDKPhotoDuplicatesClient: Sendable {
    func findPhotoDuplicates(
        queries: [PhotoDuplicateQuery],
        matchTypes: Set<PhotoDuplicateMatchType>,
        sha1Provider: @escaping PhotoDuplicateSha1Provider,
        cancellationToken: UUID,
        onResult: @escaping PhotoDuplicateResultCallback
    ) async throws
    func cancelFindPhotoDuplicates(cancellationToken: UUID) async throws
}

extension EncryptedMemoriesClient: SDKPhotoDuplicatesClient {}

enum ProtonUploadDedupeError: LocalizedError {
    /// The photos root link carried no `FolderProperties.NodeHashKey` - without it no
    /// Proton-compatible identity can be computed, so dedupe (and upload preflight) must fail
    /// rather than guess.
    case missingRootHashKey
    /// The SDK finished the exact lookup without an answer for the one query. Nothing proves that no copy exists.
    case missingExactAnswer
    /// The SDK answered the one query more than once. Two answers can disagree, so none of them counts.
    case conflictingExactAnswers

    var errorDescription: String? {
        switch self {
        case .missingRootHashKey: "The photo library's hash key is unavailable."
        case .missingExactAnswer: "The duplicate lookup returned no answer."
        case .conflictingExactAnswers: "The duplicate lookup returned more than one answer."
        }
    }
}

/// `UploadDuplicateChecking` over the real Proton account: resolves and caches the photos-root
/// hash key through the Drive key chain (share key, root node key, and decrypted `NodeHashKey`),
/// computes the identity HMACs, and queries the find-duplicates endpoint.
///
/// Privacy: never logs names, hashes, or key material - only counts.
actor ProtonUploadDedupeService: UploadDuplicateChecking {
    private let session: DriveSession
    private let crypto: DriveCrypto
    private let photosClient: any SDKPhotoDuplicatesClient
    private let contentIndexStore: any UploadRemoteContentIndexStore
    private let lineageIndexStore: UploadRemoteLineageIndexStore?
    private let contextProvider: @Sendable () async throws -> PhotosShareContext
    private let firstBuildGate: TimelineMetadataStartGate?
    private let workMeasurements: SupportWorkMeasurements?
    /// Splits the duplicate ranking on the screen. Invalidated per link, so a changed file never keeps a stale
    /// fingerprint. Nil when the account has no usable fingerprint store.
    private let fingerprintCache: ExactDuplicateFingerprintCache?

    struct Material: Sendable {
        let context: PhotosShareContext
        let rootKey: UnlockableKey
        let hashKey: Data
        let epoch: String
    }

    private var material: Material?
    private var materialTask: Task<Material, any Error>?
    let rootMaterialResolver: PhotosRootMaterialResolver
    private let ownsRootMaterialResolver: Bool
    private var remoteContentIndexTask: Task<Void, any Error>?
    /// Names the build in `remoteContentIndexTask`, so a build that ends clears only itself.
    private var remoteContentIndexBuild = 0
    /// Every build that has not ended, also one that an invalidation cancelled. Shutdown waits for all of them.
    private var unfinishedRemoteContentIndexBuilds: [Int: Task<Void, any Error>] = [:]
    /// A preparation stopped waiting while a build ran; the timeline metadata pass then waits for that build to end.
    private var metadataPassWaitsForBuild = false
    /// The backup reported that it prepares no index while a build had not ended. The end of the last build releases
    /// the metadata pass, whether or not that build rebuilt the lineage.
    private var metadataPassWaitsOnlyForRunningBuilds = false
    /// Set when the account's work ends. No build starts after it.
    private var isShutDown = false
    private var remoteIndexProgressHandlers: [UUID: @Sendable (UploadRemoteIndexPreparationProgress) async -> Void] =
        [:]
    private var remoteContentIndexGeneration = 0
    private var lastRemoteContentRefreshAt: Date?
    /// Counts the trashes and restores of main photos on this device. A refresh that ran across one is not current.
    private var remoteMainsChangedCount = 0
    /// The key epochs whose missing lineage index this launch rebuilt.
    private var rebuiltLineageEpochs: Set<String> = []
    private static let remoteContentIndexLifetime: TimeInterval = 15
    /// Four metadata requests overlap network latency without producing the unbounded request fan-out
    /// used by the reference client. Decryption and the transactional store update remain serialized.
    static let remoteMetadataRequestConcurrency = 4
    private static let remoteMetadataWindow =
        UploadDedupePipeline.protonDuplicateBatchSize * remoteMetadataRequestConcurrency
    /// One repair reads at most one metadata window of unresolved lineage links. A full sweep repeats after the
    /// interval, and a link that two reads this far apart do not find leaves the index as gone.
    private static let lineageRepairLimit = remoteMetadataWindow
    static let lineageRepairSweepInterval: TimeInterval = 5 * 60
    /// One refresh reads at most one request batch of failed content rows again, each row at most once per interval.
    static let contentRetryLimit = UploadDedupePipeline.protonDuplicateBatchSize
    static let contentRetryInterval: TimeInterval = 60 * 60

    init(
        session: DriveSession,
        crypto: DriveCrypto,
        rootMaterialResolver: PhotosRootMaterialResolver? = nil,
        photosClient: any SDKPhotoDuplicatesClient,
        contentIndexStore: any UploadRemoteContentIndexStore,
        lineageIndexStore: UploadRemoteLineageIndexStore? = nil,
        material: Material? = nil,
        firstBuildGate: TimelineMetadataStartGate? = nil,
        workMeasurements: SupportWorkMeasurements? = nil,
        fingerprintCache: ExactDuplicateFingerprintCache? = nil,
        contextProvider: @Sendable @escaping () async throws -> PhotosShareContext
    ) {
        self.firstBuildGate = firstBuildGate
        self.workMeasurements = workMeasurements
        self.material = material
        self.session = session
        self.crypto = crypto
        self.rootMaterialResolver = rootMaterialResolver ?? PhotosRootMaterialResolver()
        self.ownsRootMaterialResolver = rootMaterialResolver == nil
        self.photosClient = photosClient
        self.contentIndexStore = contentIndexStore
        self.lineageIndexStore = lineageIndexStore
        self.contextProvider = contextProvider
        self.fingerprintCache = fingerprintCache
        // Only the launch that created the lineage index runs the first full build; any other launch opens at once.
        if lineageIndexStore?.acceptsWrites != true || lineageIndexStore?.createdFile != true {
            firstBuildGate?.open()
        }
    }

    // MARK: UploadDuplicateChecking

    func nameHash(forCorrectedName name: String) async throws -> String {
        ProtonPhotoHMAC.hex(message: name, key: try await resolveMaterial().hashKey)
    }

    func nameHashes(forCorrectedNames names: [String]) async throws -> [String] {
        let key = try await resolveMaterial().hashKey
        return names.map { ProtonPhotoHMAC.hex(message: $0, key: key) }
    }

    func contentHash(forSHA1Hex sha1Hex: String) async throws -> String {
        ProtonPhotoHMAC.hex(message: sha1Hex, key: try await resolveMaterial().hashKey)
    }

    func ownPhotosVolumeID() async throws -> String { try await resolveMaterial().context.volumeID }

    func hashKeyEpoch() async throws -> String {
        try await resolveMaterial().epoch
    }

    func findDuplicates(nameHashes: [String]) async throws -> [RemotePhotoDuplicate] {
        let context = try await resolveMaterial().context
        let entries = try await readFromProton {
            try await session.findPhotoDuplicates(volumeID: context.volumeID, nameHashes: nameHashes)
        }
        DebugLog.log("[Dedupe] duplicates query hashes=\(nameHashes.count) matches=\(entries.count)")
        return entries.map(Self.remoteDuplicate)
    }

    /// One row of the duplicates answer for the duplicate check. A LinkState that the app does not know is no state,
    /// and an empty LinkID is no link: the check never reads it (#1677).
    static func remoteDuplicate(_ entry: PhotoDuplicateEntry) -> RemotePhotoDuplicate {
        RemotePhotoDuplicate(
            nameHash: entry.hash,
            contentHash: entry.contentHash,
            linkState: entry.linkState.flatMap(RemotePhotoDuplicate.LinkState.init(rawValue:)),
            linkID: entry.linkID.flatMap { $0.isEmpty ? nil : $0 },
            clientUID: entry.clientUID
        )
    }

    func findExactActiveDuplicates(correctedName: String, sha1Digest: Data) async throws -> [PhotoUID] {
        do {
            let matches = try await exactTimelineMatches(correctedName: correctedName, sha1Digest: sha1Digest)
            DebugLog.log("[Dedupe] SDK exact query matches=\(matches.count)")
            return matches
        } catch {
            if UploadError.isCancellation(error) { throw error }
            if ProtonFailureClassifier.containsSDKCancellation(error) { throw CancellationError() }
            // Keep the already-proven detailed endpoint as a compatibility fallback if the
            // fresh wrapper/native route fails.
            DebugLog.log("[Dedupe] SDK exact query unavailable; using detailed fallback - \(error)")
            return []
        }
    }

    /// The query ID of the one photo that the exact lookup asks for.
    static let exactQueryID = "exact"

    /// Asks the SDK for the copies of one photo in the timeline: an active photo with the same name and content.
    /// Every other answer is no copy, and a failed query throws:
    /// - An unfinished upload matches by name alone and may be a copy that another device has not finished.
    /// - The SDK kind `removed` stands for a trashed or deleted photo, and for a row without a link state.
    ///   The app reads a missing state first (#1609), so it never adopts this kind and does not ask for it.
    /// - A query error, a missing answer and a second answer to the one query prove nothing, so they throw. A result
    ///   for any other query ID is not an answer to this query and is ignored. The caller of this function is
    ///   `findExactActiveDuplicates`, which turns a thrown error into no match; the backup then fails closed on the
    ///   detailed rows (`UploadDedupePipeline`).
    func exactTimelineMatches(correctedName: String, sha1Digest: Data) async throws -> [PhotoUID] {
        let results = SDKEnumerationCollector<PhotoDuplicateResult>()
        let query = PhotoDuplicateQuery(queryId: Self.exactQueryID, name: correctedName)
        try await SDKCancellableOperation.run { [photosClient] cancellationToken in
            try await photosClient.findPhotoDuplicates(
                queries: [query],
                matchTypes: [.timeline],
                sha1Provider: { _ in sha1Digest },
                cancellationToken: cancellationToken,
                onResult: { results.receive(.success($0)) }
            )
        } cancel: { [photosClient] cancellationToken in
            try? await photosClient.cancelFindPhotoDuplicates(cancellationToken: cancellationToken)
        }
        let answers = try results.collected().filter { $0.queryId == Self.exactQueryID }
        guard let answer = answers.first else { throw ProtonUploadDedupeError.missingExactAnswer }
        guard answers.count == 1 else { throw ProtonUploadDedupeError.conflictingExactAnswers }
        switch answer.status {
        case .error(let error):
            throw error
        case .notDuplicate:
            return []
        case .duplicate(let matches):
            return matches.compactMap { match in
                guard case .timeline(let nodeUid, let isUnfinishedUpload, _) = match, !isUnfinishedUpload else {
                    return nil
                }
                return PhotoUID(volumeID: nodeUid.volumeID, nodeID: nodeUid.nodeID)
            }
        }
    }

    func findDuplicate(contentHash: String) async throws -> RemotePhotoDuplicate? {
        try await findDuplicates(contentHash: contentHash, limit: 1).first
    }

    /// A readable index without a match permits the upload, also while some remote photos have no readable content
    /// hash. A failed read does not.
    func findDuplicates(contentHash: String, limit: Int) async throws -> [RemotePhotoDuplicate] {
        let material = try await resolveMaterial()
        try await refreshRemoteContentIndex(material: material)
        guard
            let records = contentIndexStore.remoteContentRecords(
                contentHash: contentHash, hashKeyEpoch: material.epoch, limit: limit)
        else { throw UploadError.internalFailure(.duplicateIndexUnavailable) }
        return records.map { record in
            RemotePhotoDuplicate(
                nameHash: "", contentHash: contentHash, linkState: .active, linkID: record.remoteLinkID)
        }
    }

    func relatedPhotoLinkIDs(ofMainLinkID mainLinkID: String) async throws -> Set<String> {
        let context = try await resolveMaterial().context
        return Set(try await session.fetchRelatedPhotoLinkIDs(volumeID: context.volumeID, mainLinkID: mainLinkID))
    }

    private func attributes(of link: AlbumPhotoLinkBody, parent: DriveParentKeyRing) throws -> DedupeXAttr? {
        guard let nodeKey = link.nodeKey, let passphrase = link.nodePassphrase,
            let xAttr = link.xAttr ?? link.fileProperties?.activeRevision?.xAttr
        else { return nil }
        let key = try parent.unlockNode(key: nodeKey, passphrase: passphrase)
        let data = try crypto.decryptXAttr(xAttr, node: key)
        return try JSONDecoder().decode(DedupeXAttr.self, from: data)
    }

    func reviewTags(ofMainLinks linkIDs: [String]) async throws -> [String: Set<Int>]? {
        let requested = Set(linkIDs)
        guard !requested.isEmpty else { return [:] }
        let context = try await resolveMaterial().context
        let ids = requested.sorted()
        let size = UploadDedupePipeline.protonDuplicateBatchSize
        var tags: [String: Set<Int>] = [:]
        for start in stride(from: 0, to: ids.count, by: size) {
            let page = Set(ids[start..<min(start + size, ids.count)])
            let rows = try await session.fetchAlbumPhotoMetadata(volumeID: context.volumeID, linkIDs: page.sorted())
            var seen: Set<String> = []
            for row in rows {
                guard let link = row.link.linkID, page.contains(link), seen.insert(link).inserted else {
                    throw UploadError.internalFailure(.linkVisibilityIncomplete)
                }
                if let categories = row.photo?.tags { tags[link] = Set(categories) }
            }
        }
        return tags
    }

    func compound(ofMainLink linkID: String) async throws -> UploadRemoteCompound? {
        try await compounds(of: [linkID], trashed: [], strict: false)[linkID]?.compound
    }

    func editCompounds(earlier: String?, replacement: String, own: Bool) async throws -> [String: UploadRemoteCompound]
    {
        let pair = [earlier, replacement].compactMap { $0 }
        let read = try await readCompounds(pair, trashed: [], strict: false, library: own ? pair : [replacement])
        let files = read.compactMapValues(\.compound)
        return files.count == pair.count ? files : [:]
    }

    func compound(ofTrashedMainLink linkID: String) async throws -> UploadRemoteCompound? {
        try await compounds(of: [linkID], trashed: [linkID], strict: false)[linkID]?.compound
    }

    func compounds(
        of mains: [String], trashed: Set<String>, strict: Bool
    ) async throws -> [String: UploadCompoundSnapshot] {
        try await readCompounds(mains, trashed: trashed, strict: strict)
    }

    func libraryCompounds(of mains: [String]) async throws -> [String: UploadCompoundSnapshot] {
        try await readCompounds(mains, trashed: [], strict: true, library: mains)
    }

    /// Keep each main with its files. Only an oversized photo needs more than one answer.
    private static func resourcePages(_ mains: [String], related: [String: Set<String>]) -> [[String]] {
        let limit = UploadDedupePipeline.protonDuplicateBatchSize
        var pages: [[String]] = []
        for main in mains {
            let children = (related[main] ?? []).sorted()
            if children.count >= limit {
                pages += children.chunked(by: limit - 1).map { [main] + $0 }
            } else {
                if (pages.last?.count ?? limit) + children.count >= limit { pages.append([]) }
                pages[pages.count - 1].append(main)
                pages[pages.count - 1] += children
            }
        }
        return pages
    }

    /// Keep observations even from rejected rows. Each resource belongs to exactly one requested main.
    private func readCompounds(
        _ mains: [String], trashed: Set<String>, strict: Bool, library: [String] = []
    ) async throws -> [String: UploadCompoundSnapshot] {
        guard !mains.isEmpty else { return [:] }
        let material = try await resolveMaterial()
        var rows: [AlbumPhotoMetadata] = []
        var complete = Set(mains).count == mains.count
        for page in mains.chunked(by: UploadDedupePipeline.protonDuplicateBatchSize) {
            do {
                let response = try await session.readAlbumPhotoMetadata(
                    volumeID: material.context.volumeID, linkIDs: page)
                let expected = Set(page)
                let received = response.links ?? []
                rows += received
                if !response.isComplete || !received.allSatisfy({ $0.link.linkID.map(expected.contains) == true }) {
                    complete = false
                }
            } catch {
                if !strict || rows.isEmpty { throw error }
                complete = false
                break
            }
        }
        var snapshots: [String: UploadCompoundSnapshot] = [:]
        var owners: [String: Set<String>] = [:]
        let byMain = Dictionary(grouping: rows, by: \.link.linkID)
        for link in mains {
            let named = Set((byMain[link] ?? []).flatMap(\.relatedPhotoLinkIDs)).subtracting([link])
            snapshots[link] = (nil, named)
            for id in named.union([link]) { owners[id, default: []].insert(link) }
        }
        guard complete else { return snapshots }
        let related = snapshots.mapValues(\.named)
        var resources: [String: AlbumPhotoLinkBody] = [:]
        var invalid = Set<String>()
        for page in Self.resourcePages(mains, related: related) {
            let metadata: AlbumMetadataResponse<AlbumPhotoLinkBody>
            do {
                metadata = try await session.readPhotoLinksMetadata(shareID: material.context.shareID, linkIDs: page)
            } catch {
                try Task.checkCancellation()
                if !strict { throw error }
                return snapshots
            }
            let expected = Set(page)
            var missing = expected
            var unexpected = false
            for row in metadata.links ?? [] {
                guard let id = row.linkID else {
                    unexpected = true
                    continue
                }
                let revision = row.fileProperties?.activeRevision
                if snapshots[id] != nil {
                    snapshots[id]?.named.formUnion(revision?.observedRelatedPhotoLinkIDs ?? [])
                    snapshots[id]?.named.remove(id)
                }
                if let parent = revision?.photo?.mainPhotoLinkID, parent != id { snapshots[parent]?.named.insert(id) }
                if !expected.contains(id) { unexpected = true }
                // A repeated main must be present exactly once on each page and agree in every field.
                if missing.remove(id) == nil || resources[id].map({ $0 != row }) == true { invalid.insert(id) }
                resources[id] = row
            }
            invalid.formUnion(missing)
            guard metadata.isComplete, !unexpected else {
                if !strict { _ = try metadata.rows(requiringCompleteResponse: true) }
                return snapshots
            }
        }
        for link in mains {
            let state = trashed.contains(link) ? 2 : 1
            guard let matches = byMain[link], matches.count == 1, let main = matches.first,
                let photo = main.mainPhoto(id: link, state: state),
                let children = related[link],
                snapshots[link]?.named == children,
                !strict || (main.link.state == state && photo.carriesMainPhotoLinkID && photo.hasValidCaptureTime)
            else { continue }
            let ids = children.union([link])
            guard ids.isDisjoint(with: invalid), ids.allSatisfy({ owners[$0]?.count == 1 }) else { continue }
            let files = ids.sorted().compactMap { resources[$0] }
            guard files.confirmsMembers(of: link, related: children, state: state) else { continue }
            let skipped = Set(files.filter { library.contains(link) && $0.state == 2 }.compactMap(\.linkID))
                .subtracting([link])
            do {
                snapshots[link]?.compound = try decodeCompound(
                    of: link, resources: files.filter { !skipped.contains($0.linkID ?? "") }, photo: photo,
                    related: children.subtracting(skipped), material: material, expectedState: state, strict: strict)
            } catch {
                if !strict { throw error }
            }
        }
        return snapshots
    }

    private func decodeCompound(
        of linkID: String, resources: [AlbumPhotoLinkBody], photo photosRow: AlbumPhotoMetadata.Photo,
        related: Set<String>, material: Material, expectedState: Int, strict: Bool
    ) throws -> UploadRemoteCompound? {
        try crypto.withParentRing(material.rootKey) { parent in
            guard let currentMain = resources.first(where: { $0.linkID == linkID }),
                let role = currentMain.fileProperties?.activeRevision?.photo
            else { return nil }
            if strict {
                guard role.captureTime.map({ $0 == photosRow.captureTime }) ?? true,
                    currentMain.photoProperties?.tags.map({ raw in photosRow.tags.map { Set(raw) == Set($0) } == true })
                        ?? true
                else { return nil }
            }
            var files: [String: UploadRemoteCompound.File] = [:]
            var mainAttributes: DedupeXAttr?
            for resource in resources {
                guard let resourceID = resource.linkID, !strict || resource.photoProperties?.hasValidTags != false,
                    resource.state == 1 || (expectedState == 2 && resource.state == 2),
                    let photo = resource.fileProperties?.activeRevision?.photo,
                    let armoredName = resource.name, let mimeType = resource.mimeType, !mimeType.isEmpty,
                    let attributes = try attributes(of: resource, parent: parent),
                    let sha1 = attributes.common?.digests?.sha1,
                    UploadContentSHA1.digest(fromHex: sha1) != nil
                else { return nil }
                let clearName = try parent.decryptName(armoredName)
                let correctedName = ProtonPhotoNameCorrection.correctedName(for: clearName)
                guard !correctedName.isEmpty, files[resourceID] == nil else { return nil }
                if resourceID == linkID { mainAttributes = attributes }
                files[resourceID] = UploadRemoteCompound.File(
                    linkID: resourceID,
                    contentHash: ProtonPhotoHMAC.hex(message: sha1.lowercased(), key: material.hashKey),
                    nameHash: ProtonPhotoHMAC.hex(message: correctedName, key: material.hashKey), mimeType: mimeType,
                    tags: resource.photoProperties?.tags.map(Set.init),
                    captureDate: photo.captureTime.flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil })
            }
            guard Set(files.keys) == related.union([linkID]), let mainFile = files[linkID],
                let tags = photosRow.tags
            else { return nil }
            let date = mainAttributes?.iOSPhotos?.modificationTime.flatMap(InternetDateParser().date(from:))
            let captureDate = photosRow.captureTime.flatMap { value -> Date? in
                value.isFinite ? Date(timeIntervalSince1970: value) : nil
            }
            return UploadRemoteCompound(
                main: mainFile, related: related.sorted().compactMap { files[$0] }, tags: Set(tags),
                externalIdentifier: mainAttributes?.iOSPhotos?.iCloudID, captureDate: captureDate,
                modificationDate: date,
                allRelatedLinkIDs: Set(photosRow.relatedPhotoLinkIDs))
        }
    }

    func linkVisibility(of linkIDs: [String]) async throws -> [String: RemoteLinkVisibility] {
        try await linkVisibility(of: linkIDs, requiresCompleteResponse: true)
    }

    func backupProofLinkVisibility(of linkIDs: [String]) async throws -> [String: RemoteLinkVisibility] {
        try await ProtonRequestContext.$fixedAPIPriority.withValue(.maintenance) {
            try await readLinkVisibility(of: linkIDs, requiresCompleteResponse: true, requiresExplicitPhotoRole: false)
        }
    }

    func linkVisibility(
        of linkIDs: [String], requiresCompleteResponse: Bool
    ) async throws -> [String: RemoteLinkVisibility] {
        try await readLinkVisibility(
            of: linkIDs, requiresCompleteResponse: requiresCompleteResponse, requiresExplicitPhotoRole: true)
    }

    private func readLinkVisibility(
        of linkIDs: [String], requiresCompleteResponse: Bool, requiresExplicitPhotoRole: Bool
    ) async throws -> [String: RemoteLinkVisibility] {
        guard !linkIDs.isEmpty else { return [:] }
        let context = try await resolveMaterial().context
        return try await readFromProton {
            try await session.fetchLinkVisibility(
                shareID: context.shareID, linkIDs: linkIDs, requiresCompleteResponse: requiresCompleteResponse,
                requiresExplicitPhotoRole: requiresExplicitPhotoRole)
        }
    }

    private func readFromProton<Value: Sendable>(_ read: () async throws -> Value) async throws -> Value {
        do {
            return try await read()
        } catch {
            throw ProtonFailureClassifier.temporaryAPIError(error) ?? error
        }
    }

    func backupProofLinkStateSnapshot(of linkIDs: [String]) async throws -> UploadLinkStateSnapshot {
        try await ProtonRequestContext.$fixedAPIPriority.withValue(.maintenance) {
            try await linkStateSnapshot(of: linkIDs)
        }
    }

    func linkStateSnapshot(of linkIDs: [String]) async throws -> UploadLinkStateSnapshot {
        guard !linkIDs.isEmpty else { return .init(states: [:], complete: true) }
        let context = try await resolveMaterial().context
        return try await session.fetchLinkStateSnapshot(shareID: context.shareID, linkIDs: linkIDs)
    }

    func remoteContentIndexHealth() async throws -> UploadRemoteContentIndexHealth {
        let material = try await resolveMaterial()
        try await refreshRemoteContentIndex(material: material)
        let health = contentIndexStore.remoteContentIndexHealth(hashKeyEpoch: material.epoch)
        guard health != .unavailable else {
            throw UploadError.internalFailure(.duplicateIndexUnavailable)
        }
        return health
    }

    func activeMainLinkIDs(
        forExternalIdentifier identifier: String
    ) async throws -> (links: Set<String>, complete: Bool) {
        try await lineageRead(unavailable: []) {
            $0.activeMainLinkIDs(forExternalIdentifier: identifier, hashKeyEpoch: $1)
        }
    }

    func replacingMainLinkIDs(ofReplacedLink linkID: String) async throws -> (links: Set<String>, complete: Bool) {
        try await lineageRead(unavailable: []) { $0.replacingMainLinkIDs(ofReplacedLink: linkID, hashKeyEpoch: $1) }
    }

    func externalIdentifier(ofMainLink linkID: String) async throws -> (identifier: String?, complete: Bool) {
        try await lineageRead(unavailable: nil) { $0.externalIdentifier(ofMainLink: linkID, hashKeyEpoch: $1) }
    }

    func replacedLinkIDs(ofReplacingMain linkID: String) async throws -> (links: Set<String>, complete: Bool) {
        try await lineageRead(unavailable: []) { $0.replacedLinkIDs(ofReplacingMain: linkID, hashKeyEpoch: $1) }
    }

    /// One lineage read: refreshes the remote index, reads from the lineage store with the hash key epoch, and reports
    /// whether the lineage health is complete. Without a lineage store the answer is `unavailable` and incomplete.
    private func lineageRead<Value>(
        unavailable: Value, _ read: (UploadRemoteLineageIndexStore, String) -> Value
    ) async throws -> (Value, Bool) {
        let material = try await resolveMaterial()
        try await refreshRemoteContentIndex(material: material)
        guard let lineageIndexStore else { return (unavailable, false) }
        let value = read(lineageIndexStore, material.epoch)
        return (value, lineageHealth(material: material) == .complete)
    }

    /// The lineage index fills only in a full index build. An account indexed before the lineage index existed, or
    /// one whose lineage checkpoint fell behind, has none. The index preparation of the backup and of Duplicates then
    /// rebuilds the index once in each launch for each key epoch, with the progress of a content build. A photo's
    /// resolve never starts that build: it reads the incomplete lineage index, which keeps its reads unproven. A store
    /// that cannot write never rebuilds.
    private func rebuildsMissingLineage(material: Material) -> Bool {
        guard let lineageIndexStore, lineageIndexStore.acceptsWrites, !rebuiltLineageEpochs.contains(material.epoch)
        else { return false }
        return lineageHealth(material: material) == .incomplete
    }

    /// Read after the lookup: a failed lookup marks the store incomplete.
    private func lineageHealth(material: Material) -> UploadRemoteLineageIndexHealth {
        lineageIndexStore?.health(
            hashKeyEpoch: material.epoch,
            contentCheckpoint: contentIndexStore.remoteContentIndexCheckpoint(hashKeyEpoch: material.epoch))
            ?? .incomplete
    }

    func prepareRemoteIndex(
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void
    ) async throws {
        let token = UUID()
        remoteIndexProgressHandlers[token] = progress
        firstBuildGate?.buildStarted()
        // A finished or failed preparation releases the timeline metadata pass held for the first full build. A
        // cancelled preparation leaves a running build, which releases the pass when it ends.
        defer {
            if remoteContentIndexTask == nil {
                metadataPassWaitsForBuild = false
                firstBuildGate?.open()
            } else {
                metadataPassWaitsForBuild = true
            }
        }
        await progress(.init(phase: .loading))
        defer { remoteIndexProgressHandlers[token] = nil }
        let material = try await resolveMaterial()
        if let checkpoint = contentIndexStore.remoteContentIndexBuildCheckpoint(hashKeyEpoch: material.epoch) {
            await progress(.init(phase: .indexing, completed: checkpoint.cursor, total: checkpoint.total))
        }
        let rebuildsLineage = rebuildsMissingLineage(material: material)
        try await refreshRemoteContentIndex(material: material, rebuildsMissingLineage: rebuildsLineage)
        // A failed rebuild throws above and runs again with the next preparation.
        if rebuildsLineage { rebuiltLineageEpochs.insert(material.epoch) }
        guard contentIndexStore.remoteContentIndexHealth(hashKeyEpoch: material.epoch) != .unavailable else {
            throw UploadError.internalFailure(.duplicateIndexUnavailable)
        }
        await progress(.init(phase: .ready))
    }

    /// The backup ended its pass without preparing the index, for a reason that lasts until the person acts. The
    /// timeline metadata pass then need not wait for a first full build. A preparation that is about to start a build
    /// releases the pass itself when it ends. A build that has not ended, also one that an invalidation cancelled,
    /// still reads the library, so the end of the last such build releases the pass.
    func remoteIndexPreparationNotNeeded() async {
        guard remoteIndexProgressHandlers.isEmpty else { return }
        guard unfinishedRemoteContentIndexBuilds.isEmpty else {
            metadataPassWaitsOnlyForRunningBuilds = true
            return
        }
        metadataPassWaitsForBuild = false
        firstBuildGate?.open()
    }

    func findRemoteAssetProofs(
        for identities: [UploadBackupExternalIdentity]
    ) async throws -> [UploadBackupExternalIdentity: UploadRemoteAssetIndexRecord] {
        guard !identities.isEmpty else { return [:] }
        let material = try await resolveMaterial()
        try await refreshRemoteContentIndex(material: material)
        let candidates = contentIndexStore.remoteAssetRecords(for: identities, hashKeyEpoch: material.epoch)
        let ids = Set(candidates.values.flatMap(\.remoteLinkIDs)).sorted()
        guard !ids.isEmpty else { return [:] }
        // The index proves which local revision the links represent. Read the links again before allowing a new
        // backup to settle: a removal on another device can arrive before its event updates this index.
        let mainsChange = remoteMainsChangedCount
        let generation = remoteContentIndexGeneration
        let metadata = try await ProtonRequestContext.$fixedAPIPriority.withValue(.maintenance) {
            try await session.fetchLinkVisibility(
                shareID: material.context.shareID, linkIDs: ids, requiresCompleteResponse: true)
        }
        try Task.checkCancellation()
        guard generation == remoteContentIndexGeneration else { throw CancellationError() }
        guard mainsChange == remoteMainsChangedCount else { return [:] }
        return candidates.filter { _, proof in
            guard let main = proof.remoteLinkIDs.first else { return false }
            return metadata.confirmsBackup(
                main: main, related: proof.remoteLinkIDs.dropFirst(), rejectDraftMain: false)
        }
    }

    /// A running build keeps going and a staged build stays: its rows predate the trash, and the trash is an event
    /// after the build's event, so the refresh after the build applies it. Until then no refresh counts as current.
    func remoteMainsChangedHere() async {
        remoteMainsChangedCount += 1
        lastRemoteContentRefreshAt = nil
    }

    /// Ends the running index build before the account's stores close, and lets no new build start. The build keeps its
    /// resumable position for the next sign-in of the account.
    func shutdown() async {
        isShutDown = true
        remoteContentIndexGeneration += 1
        lastRemoteContentRefreshAt = nil
        remoteContentIndexTask = nil
        let unfinished = Array(unfinishedRemoteContentIndexBuilds.values)
        for build in unfinished { build.cancel() }
        let resolving = materialTask
        resolving?.cancel()
        if ownsRootMaterialResolver { await rootMaterialResolver.shutdown() }
        _ = await resolving?.result
        for build in unfinished { _ = await build.result }
    }

    /// True while a build has not ended.
    var hasUnfinishedRemoteContentIndexBuild: Bool { !unfinishedRemoteContentIndexBuilds.isEmpty }

    /// The builds that have not ended.
    var unfinishedRemoteContentIndexBuildCount: Int { unfinishedRemoteContentIndexBuilds.count }

    func invalidateCachedRemoteState() async {
        // Callers that hold the service directly can reach it after the shutdown. The stores may be closed by then.
        guard !isShutDown else { return }
        remoteContentIndexGeneration += 1
        lastRemoteContentRefreshAt = nil
        remoteContentIndexTask?.cancel()
        remoteContentIndexTask = nil
        if let material {
            _ = contentIndexStore.invalidateRemoteContentIndexBuild(hashKeyEpoch: material.epoch)
        }
    }

    func recordUploaded(contentHash: String, remoteLinkID: String) async {
        // The check follows the `await`: a shutdown can begin while the material resolves.
        guard let material = try? await resolveMaterial(), !isShutDown else { return }
        _ = contentIndexStore.upsertRemoteContentRecord(
            UploadRemoteContentIndexRecord(
                contentHash: contentHash,
                hashKeyEpoch: material.epoch,
                remoteLinkID: remoteLinkID
            ))
    }

    // MARK: Key material

    /// Share bootstrap + root link fetch + key-chain decryption, resolved once and cached for the
    /// service's lifetime (the bridge is rebuilt on sign-in, so the cache can't outlive the
    /// account). Coalesced behind a task so concurrent first calls resolve once.
    private func resolveMaterial() async throws -> Material {
        try Task.checkCancellation()
        guard !isShutDown else { throw CancellationError() }
        if let material { return material }
        if let materialTask { return try await materialTask.valueUntilCancelled() }
        let task = Task { [self] in
            defer { materialTask = nil }
            return try await loadMaterial()
        }
        materialTask = task
        return try await task.valueUntilCancelled()
    }

    private func loadMaterial() async throws -> Material {
        let context = try await contextProvider()
        let common: PhotosRootMaterialResolver.Material
        do {
            common = try await rootMaterialResolver.resolve(session: session, crypto: crypto, context: context)
        } catch PhotosRootMaterialError.missingHashKey {
            throw ProtonUploadDedupeError.missingRootHashKey
        }
        try Task.checkCancellation()
        guard !isShutDown else { throw CancellationError() }
        let epoch = SHA256.hash(data: common.hashKey).prefix(8).lowercaseHexString
        let resolved = Material(context: common.context, rootKey: common.rootKey, hashKey: common.hashKey, epoch: epoch)
        material = resolved
        return resolved
    }

    // MARK: Remote content index

    private func refreshRemoteContentIndex(material: Material, rebuildsMissingLineage: Bool = false) async throws {
        if !rebuildsMissingLineage, let lastRemoteContentRefreshAt,
            Date().timeIntervalSince(lastRemoteContentRefreshAt) < Self.remoteContentIndexLifetime
        {
            return
        }
        if let running = remoteContentIndexTask {
            let leftBefore = remoteMainsChangedCount
            try await running.valueUntilCancelled()
            guard rebuildsMissingLineage || remoteMainsChangedCount != leftBefore else { return }
            // A rebuild, and a refresh after a trash during the running one, run after the refreshes that started
            // before them, never beside them.
            if let newer = remoteContentIndexTask, newer != running { try await newer.valueUntilCancelled() }
        }

        // A pass that is already cancelled, or an account that is shutting down, starts no build.
        try Task.checkCancellation()
        guard !isShutDown else { throw CancellationError() }
        let session = self.session
        let crypto = self.crypto
        let store = self.contentIndexStore
        let lineageStore = self.lineageIndexStore
        let workMeasurements = self.workMeasurements
        let fingerprintCache = self.fingerprintCache
        let generation = remoteContentIndexGeneration
        let leftAtStart = remoteMainsChangedCount
        let report: @Sendable (UploadRemoteIndexPreparationProgress) async -> Void = { [weak self] value in
            await self?.emitRemoteIndexProgress(value)
        }
        remoteContentIndexBuild += 1
        let build = remoteContentIndexBuild
        // The build records its own end. A waiter whose task is cancelled, for example by an expiring background
        // window, stops waiting at once; the build keeps running for later waiters and keeps its resumable cursor.
        let task = Task { [weak self] in
            do {
                try await Self.refreshRemoteContentIndex(
                    material: material, session: session, crypto: crypto, store: store,
                    lineageStore: lineageStore, fingerprintCache: fingerprintCache,
                    rebuildsMissingLineage: rebuildsMissingLineage, progress: report,
                    workMeasurements: workMeasurements)
                await self?.finishRemoteContentIndexBuild(
                    build, material: material, rebuiltLineage: rebuildsMissingLineage, generation: generation,
                    leftAtStart: leftAtStart, succeeded: true)
            } catch {
                await self?.finishRemoteContentIndexBuild(
                    build, material: material, rebuiltLineage: rebuildsMissingLineage, generation: generation,
                    leftAtStart: leftAtStart, succeeded: false)
                throw error
            }
        }
        remoteContentIndexTask = task
        unfinishedRemoteContentIndexBuilds[build] = task
        try await task.valueUntilCancelled()
        guard remoteContentIndexGeneration == generation else { throw CancellationError() }
    }

    private func finishRemoteContentIndexBuild(
        _ build: Int, material: Material, rebuiltLineage: Bool, generation: Int, leftAtStart: Int, succeeded: Bool
    ) {
        unfinishedRemoteContentIndexBuilds[build] = nil
        if remoteContentIndexGeneration == generation {
            if remoteContentIndexBuild == build { remoteContentIndexTask = nil }
            if succeeded, remoteMainsChangedCount == leftAtStart { lastRemoteContentRefreshAt = Date() }
        }
        // A preparation that stopped waiting left the metadata pass held for the first full build. The pass starts
        // when no build runs and that build ended: this one rebuilt the lineage, or no lineage rebuild is still due.
        let firstFullBuildEnded = rebuiltLineage || !rebuildsMissingLineage(material: material)
        if metadataPassWaitsForBuild, remoteContentIndexTask == nil, firstFullBuildEnded {
            metadataPassWaitsForBuild = false
            firstBuildGate?.open()
        }
        if metadataPassWaitsOnlyForRunningBuilds, unfinishedRemoteContentIndexBuilds.isEmpty,
            remoteIndexProgressHandlers.isEmpty
        {
            metadataPassWaitsOnlyForRunningBuilds = false
            metadataPassWaitsForBuild = false
            firstBuildGate?.open()
        }
    }

    private func emitRemoteIndexProgress(_ value: UploadRemoteIndexPreparationProgress) async {
        for handler in remoteIndexProgressHandlers.values { await handler(value) }
    }

    static func refreshRemoteContentIndex(
        material: Material,
        session: DriveSession,
        crypto: DriveCrypto,
        store: any UploadRemoteContentIndexStore,
        lineageStore: UploadRemoteLineageIndexStore?,
        fingerprintCache: ExactDuplicateFingerprintCache? = nil,
        rebuildsMissingLineage: Bool = false,
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void,
        workMeasurements: SupportWorkMeasurements? = nil,
        runtime: LibraryRuntimeSnapshot = LibraryRuntimeState.shared.snapshot()
    ) async throws {
        if let checkpoint = store.remoteContentIndexCheckpoint(hashKeyEpoch: material.epoch),
            store.hasRemoteAssetIndexCheckpoint(hashKeyEpoch: material.epoch),
            !rebuildsMissingLineage
                || lineageStore.map({
                    !$0.acceptsWrites || $0.hasCheckpoint(hashKeyEpoch: material.epoch, eventID: checkpoint.eventID)
                }) ?? true
        {
            try await WorkMeasurementOperation.run(.eventUpdate, collector: workMeasurements) { measurement in
                try await applyRemoteEvents(
                    from: checkpoint, material: material, session: session, crypto: crypto,
                    store: store, lineageStore: lineageStore, progress: progress,
                    measurement: measurement, workMeasurements: workMeasurements, fingerprintCache: fingerprintCache,
                    runtime: runtime)
            }
        } else {
            try await WorkMeasurementOperation.run(.indexRebuild, collector: workMeasurements) { measurement in
                try await rebuildRemoteContentIndex(
                    material: material, session: session, crypto: crypto,
                    store: store, lineageStore: lineageStore, progress: progress, measurement: measurement,
                    fingerprintCache: fingerprintCache)
            }
        }
    }

    private static func rebuildRemoteContentIndex(
        material: Material,
        session: DriveSession,
        crypto: DriveCrypto,
        store: any UploadRemoteContentIndexStore,
        lineageStore: UploadRemoteLineageIndexStore?,
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void,
        measurement: SupportWorkMeasurementPass?,
        fingerprintCache: ExactDuplicateFingerprintCache? = nil
    ) async throws {
        await progress(.init(phase: .loading))
        let eventID = try await session.latestVolumeEventID(volumeID: material.context.volumeID)
        var sourceIDs = Set<String>()
        var relationshipGroups = RemotePhotoRelationshipGroups()
        try await session.forEachPhotosListPage(volumeID: material.context.volumeID) { page in
            try Task.checkCancellation()
            relationshipGroups.append(photos: page)
            for photo in page {
                sourceIDs.insert(photo.linkID)
                sourceIDs.formUnion(photo.relatedPhotos.map(\.linkID))
            }
        }
        let ids = sourceIDs.sorted()
        var sourceHasher = SHA256()
        for id in ids {
            sourceHasher.update(data: Data(id.utf8))
            sourceHasher.update(data: Data([0]))
        }
        let sourceFingerprint = sourceHasher.finalize().lowercaseHexString
        guard
            let build = store.beginRemoteContentIndexBuild(
                hashKeyEpoch: material.epoch,
                eventID: eventID,
                sourceFingerprint: sourceFingerprint,
                total: ids.count,
                updatedAt: Date()
            )
        else {
            throw UploadError.internalFailure(.duplicateIndexCheckpointNotSaved)
        }
        // A build that continues an interrupted one lists again for its proof pass, so it keeps no groups.
        let resumedBuild = build.cursor > 0
        if resumedBuild { relationshipGroups = RemotePhotoRelationshipGroups() }
        var lineageBuildReady = lineageStore?.prepareBuild(build, hashKeyEpoch: material.epoch) == true
        await progress(.init(phase: .indexing, completed: build.cursor, total: ids.count))
        for start in stride(from: build.cursor, to: ids.count, by: remoteMetadataWindow) {
            try Task.checkCancellation()
            let end = min(start + remoteMetadataWindow, ids.count)
            let window = Array(ids[start..<end])
            let fetched = try await fetchLinks(
                ids: window,
                shareID: material.context.shareID,
                session: session
            )
            var rows = try makeIndexRows(
                links: fetched.links,
                expectedActiveFileIDs: Set(window),
                endpointFailureIDs: fetched.endpointFailureIDs,
                material: material,
                crypto: crypto,
                generation: eventID, measurement: measurement
            )
            try await repairUnresolvedRows(
                &rows,
                links: fetched.links,
                material: material,
                session: session,
                crypto: crypto
            )
            let external = rows.externalIdentitiesByLinkID.map {
                UploadRemoteExternalIdentityRecord(remoteLinkID: $0.key, externalIdentity: $0.value)
            }
            if lineageBuildReady, let lineageStore {
                lineageBuildReady = lineageStore.appendBuild(
                    identities: rows.lineageRows.identities, lineage: rows.lineageRows.lineage,
                    hashKeyEpoch: material.epoch, buildID: build.buildID, nextCursor: end,
                    unresolvedRemoteLinkIDs: rows.lineageRows.unresolvedLinkIDs)
            }
            guard
                store.appendRemoteContentIndexBuild(
                    records: rows.records,
                    unresolvedIssues: rows.unresolvedIssues,
                    externalIdentities: external,
                    hashKeyEpoch: material.epoch,
                    buildID: build.buildID,
                    nextCursor: end,
                    updatedAt: Date()
                )
            else {
                throw UploadError.internalFailure(.duplicateIndexCheckpointNotSaved)
            }
            await progress(.init(phase: .indexing, completed: end, total: ids.count))
        }
        await progress(.init(phase: .applyingChanges, completed: ids.count, total: ids.count))
        guard
            let externalIdentities = store.stagedRemoteExternalIdentities(
                hashKeyEpoch: material.epoch, buildID: build.buildID)
        else { throw UploadError.internalFailure(.duplicateIndexNotSaved) }
        // The first pass establishes the deterministic checkpoint source. The proof pass needs the relationships
        // of the library after the metadata is staged. When no event followed the event of the first pass, the
        // library is taken as unchanged (an assumption: the event feed does not lag the listing) and the groups of the
        // first pass stand for a new listing. Every other case lists the relationship pages again and retains only
        // the proof accumulator rather than the full remote listing. Cross-page ambiguity remains global inside the
        // accumulator.
        var proofAccumulator = RemotePhotoAssetProofBuilder.Accumulator(hashKeyEpoch: material.epoch)
        if !resumedBuild,
            try await libraryUnchanged(since: eventID, volumeID: material.context.volumeID, session: session)
        {
            try proofAccumulator.append(groups: relationshipGroups, externalIdentitiesByLinkID: externalIdentities)
        } else {
            try await session.forEachPhotosListPage(volumeID: material.context.volumeID) { page in
                try Task.checkCancellation()
                proofAccumulator.append(
                    photos: page,
                    externalIdentitiesByLinkID: externalIdentities
                )
            }
        }
        let remoteAssetRecords = try proofAccumulator.finish()
        let checkpoint = UploadRemoteContentIndexCheckpoint(eventID: eventID, refreshedAt: Date())
        guard
            store.finishRemoteContentIndexBuild(
                remoteAssetRecords: remoteAssetRecords,
                hashKeyEpoch: material.epoch,
                buildID: build.buildID,
                checkpoint: checkpoint
            )
        else {
            throw UploadError.internalFailure(.duplicateIndexNotSaved)
        }
        if let lineageStore {
            if !lineageBuildReady || !lineageStore.finishBuild(build, hashKeyEpoch: material.epoch) {
                measurement?.finish(.partial)
                DebugLog.log("[Dedupe] lineage index build could not be saved; reads remain incomplete")
            }
        }
        // A rebuild replaces the whole index: the details of the old cursor, and of another key epoch, never stand
        // at the rebuilt cursor. Reset empties the whole store (scope mismatch wipes on epoch change).
        fingerprintCache?.reset(
            volumeID: material.context.volumeID, hashKeyEpoch: material.epoch, to: eventID)
        DebugLog.log(
            "[Dedupe] remote content index rebuilt links=\(ids.count)"
        )
    }

    /// Whether the groups of the first listing pass stand for a new listing: the event feed holds no event after
    /// `eventID`. A request that fails answers no, so the caller lists again. This assumes that the event feed does
    /// not lag the listing: a change that is in the listing is in the feed already. If the feed lagged, a change
    /// after the first pass could be missing from the groups until its event arrives. An event after the checkpoint
    /// is read by the next event update, as for any change after the proof pass.
    private static func libraryUnchanged(
        since eventID: String, volumeID: String, session: DriveSession
    ) async throws -> Bool {
        do {
            let page = try await session.fetchVolumeEvents(volumeID: volumeID, since: eventID)
            return RemotePhotoRelationshipGroups.replaysFirstPass(
                resumedBuild: false, since: eventID, page: page)
        } catch {
            try UploadError.rethrowIfCancelled(error, nativeCancellation: .preserveOriginal)
            DebugLog.log("[Dedupe] event check for the proof pass failed; listing again")
            return false
        }
    }

    private static func applyRemoteEvents(
        from checkpoint: UploadRemoteContentIndexCheckpoint,
        material: Material,
        session: DriveSession,
        crypto: DriveCrypto,
        store: any UploadRemoteContentIndexStore,
        lineageStore: UploadRemoteLineageIndexStore?,
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void = { _ in },
        measurement: SupportWorkMeasurementPass?,
        workMeasurements: SupportWorkMeasurements?,
        fingerprintCache: ExactDuplicateFingerprintCache? = nil,
        runtime: LibraryRuntimeSnapshot
    ) async throws {
        await progress(.init(phase: .applyingChanges))
        var eventID = checkpoint.eventID
        let eventLineageStore = lineageStore.flatMap {
            $0.hasCheckpoint(hashKeyEpoch: material.epoch, eventID: checkpoint.eventID) ? $0 : nil
        }
        var lineageSaveFailed = false
        var visitedCursors: Set<String> = [eventID]
        while true {
            try Task.checkCancellation()
            let volumeID = material.context.volumeID
            let response = try await session.getJSON(
                "/drive/volumes/\(volumeID)/events/\(eventID)", as: UploadIndexEventResponse.self)
            let page = response.page
            try Task.checkCancellation()
            if page.eventID == eventID {
                // An unchanged cursor can only end the feed. A page at that cursor cannot carry changes.
                guard !page.hasMore, page.events.isEmpty else { throw ProtonAuthError.invalidResponse }
            } else {
                guard visitedCursors.insert(page.eventID).inserted else { throw ProtonAuthError.invalidResponse }
            }
            if page.requiresRefresh {
                // The refresh rebuild runs inside its own indexRebuild pass: end the event update first, so one
                // rebuild failure stays one failed pass and the event update duration excludes the rebuild time.
                measurement?.finish(.partial)
                try await WorkMeasurementOperation.run(.indexRebuild, collector: workMeasurements) { measurement in
                    try await rebuildRemoteContentIndex(
                        material: material, session: session, crypto: crypto, store: store,
                        lineageStore: lineageStore, progress: progress, measurement: measurement,
                        fingerprintCache: fingerprintCache)
                }
                return
            }

            let relevant = page.events.filter { event in
                event.contextShareID == material.context.shareID
                    || (event.eventType == 0 && event.contextShareID == nil)
            }
            let removedIDs = Array(Set(relevant.map(\.linkID)))
            let activeFileIDs = Set(
                relevant.compactMap { event -> String? in
                    guard event.eventType != 0 else { return nil }
                    if let type = event.linkType, type != 2 { return nil }
                    if let state = event.linkState, state != 1 { return nil }
                    return event.linkID
                })
            let fetched = try await fetchLinks(
                ids: Array(activeFileIDs),
                shareID: material.context.shareID,
                session: session
            )
            var rows = try makeIndexRows(
                links: fetched.links,
                expectedActiveFileIDs: activeFileIDs,
                endpointFailureIDs: fetched.endpointFailureIDs,
                material: material,
                crypto: crypto,
                generation: page.eventID, measurement: measurement
            )
            for event in relevant where event.eventType != 0 {
                if event.linkType == nil || event.linkType == 2,
                    let state = event.linkState, RemotePhotoLineageRows.isUnknown(state: state)
                {
                    rows.lineageRows.unresolvedLinkIDs.insert(event.linkID)
                }
            }
            try await repairUnresolvedRows(
                &rows,
                links: fetched.links,
                material: material,
                session: session,
                crypto: crypto
            )
            let next = UploadRemoteContentIndexCheckpoint(eventID: page.eventID, refreshedAt: Date())
            // Drop the fingerprints of every link this page changed before the index commits the new cursor, so a
            // ranking that starts at the new cursor never reads the stale details of a changed link.
            fingerprintCache?.advance(
                volumeID: material.context.volumeID, hashKeyEpoch: material.epoch,
                from: eventID, to: page.eventID, invalidating: activeFileIDs.union(removedIDs))
            guard
                store.applyRemoteContentIndexChanges(
                    upserting: rows.records,
                    unresolvedIssues: rows.unresolvedIssues,
                    removingRemoteLinkIDs: removedIDs,
                    hashKeyEpoch: material.epoch,
                    expectedEventID: eventID,
                    checkpoint: next
                )
            else {
                throw UploadError.internalFailure(.duplicateIndexChangesNotSaved)
            }
            if let eventLineageStore,
                !eventLineageStore.applyChanges(
                    identities: rows.lineageRows.identities, lineage: rows.lineageRows.lineage,
                    removingRemoteLinkIDs: removedIDs, hashKeyEpoch: material.epoch,
                    expectedEventID: eventID, eventID: page.eventID,
                    unresolvedRemoteLinkIDs: rows.lineageRows.unresolvedLinkIDs)
            {
                // Mark the completed pass partial without hiding a later failure or cancellation.
                lineageSaveFailed = true
                DebugLog.log("[Dedupe] lineage index changes could not be saved; reads remain incomplete")
            }
            eventID = page.eventID
            if !page.hasMore { break }
        }
        // Only a completed batch leaves the loop here: pages after a failed lineage save still counted, and a
        // later failure or cancellation still ended the pass through the loop's own error paths.
        if lineageSaveFailed { measurement?.finish(.partial) }
        if runtime.allowsDuplicateCheck {
            try await retryFailedContentRows(
                store: store, eventID: eventID, material: material, session: session, crypto: crypto,
                measurement: measurement)
        }
        // After the events: a repair backlog never delays them, and it writes only at the checkpoint they reached.
        if let eventLineageStore, eventLineageStore.hasCheckpoint(hashKeyEpoch: material.epoch, eventID: eventID) {
            try await WorkMeasurementOperation.run(.lineageRepair, collector: workMeasurements) { measurement in
                try await repairUnresolvedLineage(
                    store: eventLineageStore, eventID: eventID, material: material,
                    session: session, crypto: crypto, measurement: measurement)
            }
        }
    }

    /// Requires every field that proves this volume response is complete before it can move an index cursor.
    private struct UploadIndexEventResponse: Decodable {
        let page: VolumeEventPage

        private enum CodingKeys: String, CodingKey {
            case code = "Code"
            case eventID = "EventID"
            case more = "More"
            case refresh = "Refresh"
            case events = "Events"
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let code = try values.decode(Int.self, forKey: .code)
            guard code == 1000 else { throw ProtonAuthError.invalidResponse }
            let eventID = try values.decode(String.self, forKey: .eventID)
            let more = try values.decode(Int.self, forKey: .more)
            let refresh = try values.decode(Int.self, forKey: .refresh)
            let events = try values.decode([VolumeEventPage.Item].self, forKey: .events)
            guard !eventID.isEmpty, (0...1).contains(more), (0...1).contains(refresh),
                events.allSatisfy({ $0.contextShareID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true }
                )
            else {
                throw ProtonAuthError.invalidResponse
            }
            page = VolumeEventPage(events: events, eventID: eventID, hasMore: more == 1, requiresRefresh: refresh == 1)
        }
    }

    /// Reads a bounded share of the content rows whose request failed again. A photo that reads now gets its record,
    /// and a photo that is no longer active leaves the index. A photo that fails again keeps its row.
    private static func retryFailedContentRows(
        store: any UploadRemoteContentIndexStore,
        eventID: String,
        material: Material,
        session: DriveSession,
        crypto: DriveCrypto,
        measurement: SupportWorkMeasurementPass?
    ) async throws {
        try Task.checkCancellation()
        let now = Date()
        let ids = store.claimFailedRemoteContentLinks(
            hashKeyEpoch: material.epoch, limit: contentRetryLimit,
            attemptedBefore: now.addingTimeInterval(-contentRetryInterval), now: now)
        guard !ids.isEmpty else { return }
        let fetched = try await fetchLinks(ids: ids, shareID: material.context.shareID, session: session)
        var rows = try makeIndexRows(
            links: fetched.links, expectedActiveFileIDs: Set(ids), endpointFailureIDs: fetched.endpointFailureIDs,
            material: material, crypto: crypto, generation: eventID, measurement: measurement)
        try await repairUnresolvedRows(
            &rows, links: fetched.links, material: material, session: session, crypto: crypto)
        let active = Set(rows.records.map(\.remoteLinkID) + rows.unresolvedIssues.map(\.remoteLinkID))
        let saved = store.applyRemoteContentIndexChanges(
            upserting: rows.records, unresolvedIssues: [], removingRemoteLinkIDs: ids.filter { !active.contains($0) },
            hashKeyEpoch: material.epoch, expectedEventID: eventID,
            checkpoint: .init(eventID: eventID, refreshedAt: Date()))
        DebugLog.log("[Dedupe] content retry links=\(ids.count) read=\(rows.records.count) saved=\(saved)")
    }

    /// Reads a bounded share of the unresolved lineage links again, so one failed read does not keep the index
    /// incomplete until the next full build. A link that reads now gets its rows, a link that is no longer an active
    /// photo leaves the index, and a link that fails again stays for a later sweep. A link that successful responses
    /// leave out in two sweeps is deleted for good and leaves the index; a failed request never settles a link. The
    /// lineage index stays passive for ordinary failures; request cancellation ends the refresh.
    private static func repairUnresolvedLineage(
        store: UploadRemoteLineageIndexStore,
        eventID: String,
        material: Material,
        session: DriveSession,
        crypto: DriveCrypto,
        measurement: SupportWorkMeasurementPass?
    ) async throws {
        try Task.checkCancellation()
        let ids = store.unresolvedLinkIDsForRepair(
            hashKeyEpoch: material.epoch, limit: lineageRepairLimit, sweepInterval: lineageRepairSweepInterval)
        guard !ids.isEmpty else { return }
        let fetched: RemoteMetadataFetch
        let rows: RemoteContentIndexRows
        do {
            fetched = try await fetchLinks(ids: ids, shareID: material.context.shareID, session: session)
            try Task.checkCancellation()
            rows = try makeIndexRows(
                links: fetched.links,
                expectedActiveFileIDs: Set(ids),
                endpointFailureIDs: fetched.endpointFailureIDs,
                material: material,
                crypto: crypto,
                generation: eventID, measurement: measurement
            )
        } catch {
            try UploadError.rethrowIfCancelled(error, nativeCancellation: .preserveOriginal)
            measurement?.finish(.partial)
            return
        }
        let lineage = rows.lineageRows
        let omitted = Set(ids).subtracting(fetched.links.keys).subtracting(fetched.endpointFailureIDs)
        let gone = store.linksOmittedTwice(
            omitted: omitted, returned: Set(fetched.links.keys).intersection(ids), hashKeyEpoch: material.epoch,
            interval: lineageRepairSweepInterval)
        let unresolved = lineage.unresolvedLinkIDs.subtracting(gone)
        guard
            store.applyChanges(
                identities: lineage.identities, lineage: lineage.lineage, removingRemoteLinkIDs: ids,
                hashKeyEpoch: material.epoch, expectedEventID: eventID, eventID: eventID,
                unresolvedRemoteLinkIDs: unresolved)
        else {
            measurement?.finish(.partial)
            DebugLog.log("[Dedupe] lineage repair could not be saved; reads remain incomplete")
            return
        }
        DebugLog.log(
            "[Dedupe] lineage repair links=\(ids.count) unresolved=\(unresolved.count) "
                + "endpointFailure=\(fetched.endpointFailureIDs.count) omitted=\(omitted.count - gone.count) gone=\(gone.count)"
        )
    }

    private struct RemoteMetadataFetch {
        var links: [String: AlbumPhotoLinkBody]
        var endpointFailureIDs: Set<String>
    }

    private static func fetchLinks(
        ids: [String],
        shareID: String,
        session: DriveSession
    ) async throws -> RemoteMetadataFetch {
        guard !ids.isEmpty else { return RemoteMetadataFetch(links: [:], endpointFailureIDs: []) }
        let chunks = ids.chunked(by: UploadDedupePipeline.protonDuplicateBatchSize)
        var links: [String: AlbumPhotoLinkBody] = [:]
        links.reserveCapacity(ids.count)
        var endpointFailureIDs: Set<String> = []

        typealias Reply = (rows: [AlbumPhotoLinkBody], complete: Bool)
        @Sendable func read(_ chunk: [String]) async throws -> Reply {
            try Task.checkCancellation()
            do {
                let reply = try await session.readPhotoLinksMetadata(shareID: shareID, linkIDs: chunk)
                try Task.checkCancellation()
                return (reply.links ?? [], reply.isComplete)
            } catch {
                try UploadError.rethrowIfCancelled(error, nativeCancellation: .preserveOriginal)
                return ([], false)
            }
        }
        func record(_ reply: Reply, for chunk: [String]) {
            let requested = Set(chunk)
            // Usable rows stand on their own. Only a complete, attributable reply can prove an omission.
            if !reply.complete || reply.rows.contains(where: { !requested.contains($0.linkID ?? "") }) {
                endpointFailureIDs.formUnion(chunk)
            }
            for link in reply.rows {
                if let id = link.linkID {
                    links[id] = link
                    endpointFailureIDs.remove(id)
                }
            }
        }

        let reads = try await BoundedConcurrency.throwingMap(chunks, limit: remoteMetadataRequestConcurrency, read)
        for (chunk, reply) in zip(chunks, reads) { record(reply, for: chunk) }

        let missing = ids.filter { links[$0] == nil }
        for chunk in missing.chunked(by: UploadDedupePipeline.protonDuplicateBatchSize) {
            record(try await read(chunk), for: chunk)
        }
        if links.count < ids.count {
            DebugLog.log("[Dedupe] metadata re-fetch unresolved=\(ids.count - links.count)")
        }
        return RemoteMetadataFetch(links: links, endpointFailureIDs: endpointFailureIDs)
    }

    private struct RemoteContentIndexRows {
        var records: [UploadRemoteContentIndexRecord] = []
        var unresolvedIssues: [UploadRemoteContentIndexIssue] = []
        var externalIdentitiesByLinkID: [String: UploadBackupExternalIdentity] = [:]
        var lineageRows = RemotePhotoLineageRows()
    }

    private static func makeIndexRows(
        links: [String: AlbumPhotoLinkBody],
        expectedActiveFileIDs: Set<String>,
        endpointFailureIDs: Set<String>,
        material: Material,
        crypto: DriveCrypto,
        generation: String,
        observedAt: Date = Date(),
        measurement: SupportWorkMeasurementPass? = nil
    ) throws -> RemoteContentIndexRows {
        let modificationTimes = InternetDateParser()

        var records: [UploadRemoteContentIndexRecord] = []
        records.reserveCapacity(expectedActiveFileIDs.count)
        var unresolved: [UploadRemoteContentIndexIssue] = []
        func issue(_ id: String, _ reason: UploadRemoteContentIndexIssue.Reason) -> UploadRemoteContentIndexIssue {
            UploadRemoteContentIndexIssue(
                remoteLinkID: id,
                reason: reason,
                firstObservedAt: observedAt,
                lastObservedAt: observedAt,
                lastRepairAttemptAt: nil,
                indexGeneration: generation
            )
        }
        var externalIdentitiesByLinkID: [String: UploadBackupExternalIdentity] = [:]
        externalIdentitiesByLinkID.reserveCapacity(expectedActiveFileIDs.count)
        var lineageRows = RemotePhotoLineageRows()
        // One parent ring for the links of this call; it is cleared when the call ends, also on a throw.
        try crypto.withParentRing(material.rootKey) { parentRing in
            for id in expectedActiveFileIDs {
                try Task.checkCancellation()
                guard let link = links[id] else {
                    unresolved.append(
                        issue(id, endpointFailureIDs.contains(id) ? .endpointFailure : .missingLinkMetadata))
                    lineageRows.unresolvedLinkIDs.insert(id)
                    continue
                }
                if link.type == nil || link.type == 2,
                    let state = link.state, RemotePhotoLineageRows.isUnknown(state: state)
                {
                    lineageRows.unresolvedLinkIDs.insert(id)
                }
                guard link.type == nil || link.type == 2,
                    link.state == nil || link.state == 1
                else {
                    continue
                }
                guard let nodeKey = link.nodeKey, let nodePassphrase = link.nodePassphrase else {
                    unresolved.append(issue(id, .missingKeyMetadata))
                    lineageRows.unresolvedLinkIDs.insert(id)
                    continue
                }
                guard let armoredXAttr = link.xAttr ?? link.fileProperties?.activeRevision?.xAttr else {
                    unresolved.append(issue(id, .missingEncryptedAttributes))
                    lineageRows.unresolvedLinkIDs.insert(id)
                    continue
                }
                let fileKey: UnlockableKey
                let data: Data
                do {
                    fileKey = try parentRing.unlockNode(key: nodeKey, passphrase: nodePassphrase)
                    measurement?.record(.unlockSucceeded)
                    data = try crypto.decryptXAttr(armoredXAttr, node: fileKey)
                    measurement?.record(.decryptSucceeded)
                } catch {
                    unresolved.append(issue(id, .decryptFailure))
                    lineageRows.unresolvedLinkIDs.insert(id)
                    continue
                }
                let attributes: DedupeXAttr
                do {
                    attributes = try JSONDecoder().decode(DedupeXAttr.self, from: data)
                } catch {
                    unresolved.append(issue(id, .invalidAttributes))
                    lineageRows.unresolvedLinkIDs.insert(id)
                    continue
                }
                lineageRows.merge(
                    RemotePhotoLineageRows(
                        attributes: attributes, link: link, remoteLinkID: id, hashKeyEpoch: material.epoch))
                if let iOSPhotos = attributes.iOSPhotos,
                    let cloudID = iOSPhotos.iCloudID,
                    !cloudID.isEmpty,
                    let rawDate = iOSPhotos.modificationTime,
                    let modificationDate = modificationTimes.date(from: rawDate)
                {
                    externalIdentitiesByLinkID[id] = UploadBackupExternalIdentity(
                        identifier: cloudID,
                        modificationDate: modificationDate
                    )
                }
                guard let sha1 = attributes.common?.digests?.sha1?.lowercased(), !sha1.isEmpty else {
                    unresolved.append(issue(id, .missingContentHash))
                    continue
                }
                records.append(
                    UploadRemoteContentIndexRecord(
                        contentHash: ProtonPhotoHMAC.hex(message: sha1, key: material.hashKey),
                        hashKeyEpoch: material.epoch,
                        remoteLinkID: id
                    ))
            }
        }

        return RemoteContentIndexRows(
            records: records,
            unresolvedIssues: unresolved,
            externalIdentitiesByLinkID: externalIdentitiesByLinkID,
            lineageRows: lineageRows
        )
    }

    /// One bounded repair attempt for rows whose xattrs did not yield a content hash. The remote
    /// encrypted name is decrypted locally, corrected exactly like an upload name, HMACed locally,
    /// and queried through Proton's existing duplicate endpoint. Only an exact returned LinkID may
    /// repair a row; no original bytes are downloaded.
    private static func repairUnresolvedRows(
        _ rows: inout RemoteContentIndexRows,
        links: [String: AlbumPhotoLinkBody],
        material: Material,
        session: DriveSession,
        crypto: DriveCrypto,
        attemptedAt: Date = Date()
    ) async throws {
        try Task.checkCancellation()
        guard !rows.unresolvedIssues.isEmpty else { return }
        var linkIDsByNameHash: [String: Set<String>] = [:]
        crypto.withParentRing(material.rootKey) { parentRing in
            for index in rows.unresolvedIssues.indices {
                rows.unresolvedIssues[index].lastRepairAttemptAt = attemptedAt
                let id = rows.unresolvedIssues[index].remoteLinkID
                guard let armoredName = links[id]?.name else { continue }
                do {
                    let clearName = try parentRing.decryptName(armoredName)
                    let corrected = ProtonPhotoNameCorrection.correctedName(for: clearName)
                    let nameHash = ProtonPhotoHMAC.hex(message: corrected, key: material.hashKey)
                    linkIDsByNameHash[nameHash, default: []].insert(id)
                } catch {
                    rows.unresolvedIssues[index].reason = .decryptFailure
                }
            }
        }

        var repaired: [String: UploadRemoteContentIndexRecord] = [:]
        let hashes = linkIDsByNameHash.keys.sorted()
        for start in stride(from: 0, to: hashes.count, by: UploadDedupePipeline.protonDuplicateBatchSize) {
            try Task.checkCancellation()
            let batch = Array(hashes[start..<min(start + UploadDedupePipeline.protonDuplicateBatchSize, hashes.count)])
            do {
                let duplicates = try await session.findPhotoDuplicates(
                    volumeID: material.context.volumeID,
                    nameHashes: batch
                )
                try Task.checkCancellation()
                for duplicate in duplicates {
                    guard let linkID = duplicate.linkID,
                        let expectedLinkIDs = linkIDsByNameHash[duplicate.hash],
                        expectedLinkIDs.contains(linkID),
                        duplicate.linkState == nil || duplicate.linkState == 1,
                        let contentHash = duplicate.contentHash,
                        !contentHash.isEmpty
                    else { continue }
                    repaired[linkID] = UploadRemoteContentIndexRecord(
                        contentHash: contentHash,
                        hashKeyEpoch: material.epoch,
                        remoteLinkID: linkID
                    )
                }
            } catch {
                try UploadError.rethrowIfCancelled(error, nativeCancellation: .preserveOriginal)
                let failedHashes = Set(batch)
                for index in rows.unresolvedIssues.indices {
                    let linkID = rows.unresolvedIssues[index].remoteLinkID
                    if failedHashes.contains(where: { linkIDsByNameHash[$0]?.contains(linkID) == true }) {
                        rows.unresolvedIssues[index].reason = .endpointFailure
                    }
                }
            }
        }
        rows.records.append(contentsOf: repaired.values)
        rows.unresolvedIssues.removeAll { repaired[$0.remoteLinkID] != nil }

        if !rows.unresolvedIssues.isEmpty {
            let counts = Dictionary(grouping: rows.unresolvedIssues, by: \.reason)
                .map { "\($0.key.rawValue)=\($0.value.count)" }
                .sorted()
                .joined(separator: ",")
            DebugLog.log(
                "[Dedupe] degraded remote metadata unresolved=\(rows.unresolvedIssues.count) reasons=\(counts)"
            )
        }
    }
}

// MARK: - Duplicates endpoint (DriveSession)

/// One row of `DuplicateHashes` from the find-duplicates endpoint. `linkState`: 0 = draft,
/// 1 = active, 2 = trashed. An omitted state is unknown and cannot prove deletion.
struct PhotoDuplicateEntry: Decodable {
    let hash: String
    let contentHash: String?
    let linkState: Int?
    let clientUID: String?
    let linkID: String?
    enum CodingKeys: String, CodingKey {
        case hash = "Hash"
        case contentHash = "ContentHash"
        case linkState = "LinkState"
        case
            clientUID = "ClientUID"
        case linkID = "LinkID"
    }
}

private struct PhotoDuplicatesResponse: Decodable {
    let duplicateHashes: [PhotoDuplicateEntry]

    enum CodingKeys: String, CodingKey {
        case code = "Code"
        case duplicateHashes = "DuplicateHashes"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let code = try values.decode(Int.self, forKey: .code)
        guard code == 1000 else {
            throw ProtonUploadDedupeError.missingExactAnswer
        }
        let envelope = try protonResponseEnvelope(
            decoder: decoder, knownFields: ["Code", "DuplicateHashes"], arrays: ["DuplicateHashes"])
        guard envelope.isComplete else { throw ProtonUploadDedupeError.missingExactAnswer }
        duplicateHashes = try values.decode([PhotoDuplicateEntry].self, forKey: .duplicateHashes)
        let ids = duplicateHashes.compactMap(\.linkID)
        guard Set(ids).count == ids.count else { throw ProtonUploadDedupeError.missingExactAnswer }
    }
}

extension DriveSession {
    /// Queries which of `nameHashes` already exist in the photo volume - the Proton duplicate
    /// check. Callers batch to Proton's request size (150); this sends one request.
    func findPhotoDuplicates(volumeID: String, nameHashes: [String]) async throws -> [PhotoDuplicateEntry] {
        guard !nameHashes.isEmpty else { return [] }
        let data = try await send(
            "/drive/volumes/\(volumeID)/photos/duplicates",
            method: "POST",
            body: ["NameHashes": nameHashes],
            retryOnRateLimit: true
        )
        return try JSONDecoder().decode(PhotoDuplicatesResponse.self, from: data).duplicateHashes
    }
}
