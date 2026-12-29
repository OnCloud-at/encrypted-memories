import CryptoKit
import Foundation
import PhotosCore

/// A merge of exact duplicates that moved photos to the trash and has not confirmed an active copy of its group yet.
/// The merge records it before its trash. When the merge fails or the process ends before its check, the next scan or
/// merge reads the group again and restores a copy when none stayed.
public struct ExactDuplicateMergeIntent: Sendable, Equatable, Codable {
    /// One photo that the trash of the merge takes, with the manifest rows that moved from it to the kept photo.
    public struct Member: Sendable, Equatable, Codable {
        public let link: String
        public let moves: [UploadRemoteLinkMove]
    }

    public let volumeID: String
    /// The link of the photo to keep.
    public let kept: String
    public let contentHash: String
    public let hashKeyEpoch: String
    public let members: [Member]
    /// The device clock at the trash, in seconds since 1970. It dates the trash of the merge when the server no longer
    /// knows the trashed members, for example after the person emptied the trash. Nil in records without the time.
    public let trashedAt: Int64?
    /// The active main photos whose lineage named the kept photo as replaced before the trash. Such an edit cannot be
    /// the reason why the kept photo left the library later. Nil when the read failed, and in records without it.
    public var successors: [String]? = nil
    /// File and metadata requirements found after dispatch. Older records acquire these on their first check.
    var recoveryRequirements: [String: RecoveryRequirements]? = nil
    /// A reduced evidence record has the discovered IDs but cannot authorize a substitute holder.
    var recoveryRequiresOriginals: Bool? = nil
    /// A recovery read can find evidence that a later response omits. Keep this checkpoint if its write fails.
    var recoveryReadPending: Bool? = nil
    /// The check after the trash ignores exactly these digests: the main-photo details that the kept photo lacked when
    /// the person confirmed it anyway, and the details of an attached file whose twin stays under the kept
    /// photo (`RecoveryRequirements.waiver(of:on:)`). Nil when the merge has neither.
    var waivedDetails: Set<Data>? = nil

    struct RecoveryRequirements: Codable, Equatable, Sendable {
        struct File: Codable, Hashable, Sendable {
            let link: String
            let hash: String
        }

        var files: Set<File> = []
        /// The Photos response can name an attachment even when generic metadata cannot prove its content.
        var namedRelatedLinks: Set<String> = []
        var singleValues: Set<Data> = []
        var relatedDetails: [String: Set<Data>] = [:]
        var tags: Set<Int> = []
        var albums: Set<SeriesAlbumReference> = []
        var storedDetails: Set<Data> = []
        var visibleDetails: Set<Data> = []
        var isShared = false

        /// The details of the main photo alone, without its files, tags, and albums.
        var mainDetails: Set<Data> { singleValues.union(storedDetails).union(visibleDetails) }

        /// An old unbound digest proves no consent for this source.
        func waiving(_ details: Set<Data>, on source: String) -> Self {
            guard !details.isEmpty else { return self }
            var copy = self
            let required = { !details.contains(Self.waiver(of: $0, on: source)) }
            copy.singleValues = singleValues.filter(required)
            copy.storedDetails = storedDetails.filter(required)
            copy.visibleDetails = visibleDetails.filter(required)
            for (link, signatures) in relatedDetails {
                copy.relatedDetails[link] = signatures.filter { !details.contains(Self.waiver(of: $0, on: link)) }
            }
            return copy
        }

        /// A waiver applies to one photo or attached file, even when another has the same details.
        static func waiver(of signature: Data, on link: String) -> Data {
            Data(SHA256.hash(data: Data(link.utf8) + signature))
        }

        mutating func include(_ other: Self) {
            files.formUnion(other.files)
            namedRelatedLinks.formUnion(other.namedRelatedLinks)
            singleValues.formUnion(other.singleValues)
            relatedDetails.merge(other.relatedDetails) { $0.union($1) }
            tags.formUnion(other.tags)
            albums.formUnion(other.albums)
            storedDetails.formUnion(other.storedDetails)
            visibleDetails.formUnion(other.visibleDetails)
            isShared = isShared || other.isShared
        }

        /// The journal needs equality of values for recovery, so it stores digests of the canonical fields.
        static func detailDigests<Value: Encodable>(_ values: Set<Value>) throws -> Set<Data> where Value: Hashable {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try Set(values.map { Data(SHA256.hash(data: try encoder.encode($0))) })
        }
    }

    /// One intent for each group: the volume, the kept photo, and the content of the group.
    var key: String { [volumeID, kept, contentHash].joined(separator: "|") }

    var relatedMovesByDestination: [String: [UploadRemoteLinkMove]] {
        Dictionary(grouping: members.flatMap(\.moves).filter { $0.to != kept }, by: \.to)
    }

    var links: Set<String> {
        var links = Set(members.map(\.link) + [kept])
        for move in members.flatMap(\.moves) {
            links.insert(move.from)
            links.insert(move.to)
        }
        for requirement in recoveryRequirements?.values ?? [:].values {
            links.formUnion(requirement.files.map(\.link))
            links.formUnion(requirement.namedRelatedLinks)
        }
        return links
    }
}

/// Whether a merge can record its trash.
public enum ExactDuplicateMergeJournalState: Sendable, Equatable {
    case ready
    /// The journal could not be read or written, for example after an I/O error. It stays as it is, and a merge must
    /// not start its writes.
    case unavailable
}

/// The merges that wait for the check of their kept photo.
public protocol ExactDuplicateMergeJournaling: Sendable {
    /// Makes sure that the next `record` can succeed, before the merge writes anything else.
    func prepareForWrites() -> ExactDuplicateMergeJournalState
    /// Nil when the journal cannot be read.
    func pendingMerges() -> [ExactDuplicateMergeIntent]?
    /// Records `intents` when none of their links belongs to an open merge. False when the write failed.
    func record(_ intents: [ExactDuplicateMergeIntent]) -> Bool
    /// Adds recovery evidence only if the journal still has the exact intent that was checked.
    /// A pending checkpoint requires a durable write even when the evidence matches.
    func updateRecoveryEvidence(from previous: ExactDuplicateMergeIntent, to current: ExactDuplicateMergeIntent) -> Bool
    func recordIncompleteRecovery(
        from previous: ExactDuplicateMergeIntent, to current: ExactDuplicateMergeIntent
    ) -> Bool
    /// Removes exactly these intents. A newer intent of the same group, which a later merge recorded meanwhile, stays for
    /// its own check. False when the write failed.
    func clear(_ intents: [ExactDuplicateMergeIntent]) -> Bool
}

extension ExactDuplicateMergeJournaling {
    /// True only when the journal is readable and holds no merge.
    func confirmsNoOpenMerge() -> Bool {
        pendingMerges()?.isEmpty == true
    }
}

/// The account journal keeps a version 1 record and stores its recovery evidence beside it. A sign-out removes both.
/// Each call reads both files so stores for the same account agree.
public final class ExactDuplicateMergeJournalFileStore: ExactDuplicateMergeJournaling {
    public static let fileName = "exact-duplicate-merge-intents-v1.json"

    /// Serializes the writes of every store in the process.
    private static let lock = NSLock()
    private let url: URL
    private let evidenceURL: URL
    /// Writes and removes the file. Reads and the move aside of a damaged file use the file manager.
    private let fileSystem: any DurableFileSystem

    public init(accountDataDirectory: URL, fileSystem: any DurableFileSystem = LocalDurableFileSystem()) {
        url = accountDataDirectory.appendingPathComponent(Self.fileName)
        evidenceURL = accountDataDirectory.appendingPathComponent("exact-duplicate-merge-evidence-v1.json")
        self.fileSystem = fileSystem
    }

    public func pendingMerges() -> [ExactDuplicateMergeIntent]? {
        Self.lock.withLock { read().intents }
    }

    /// Scope recovery keeps the signed-in account. A temporarily inaccessible file must wait for another read.
    package func filesToKeepForScopeRecovery() throws -> Set<String> {
        try Self.lock.withLock {
            switch read() {
            case .absent: return []
            case .decoded(let intents) where intents.isEmpty: return []
            case .unavailable: throw UploadError.internalFailure(.duplicateMergeJournalNotUpdated)
            // Damage to one file must never discard recovery evidence in the other.
            case .decoded, .damaged: return [url.lastPathComponent, evidenceURL.lastPathComponent]
            }
        }
    }

    /// True when the journal cannot be read or decoded.
    public func cannotBeRead() -> Bool {
        Self.lock.withLock { read().intents == nil }
    }

    public func prepareForWrites() -> ExactDuplicateMergeJournalState {
        Self.lock.withLock {
            guard read().intents != nil,
                FileManager.default.isWritableFile(atPath: url.deletingLastPathComponent().path)
            else { return .unavailable }
            return .ready
        }
    }

    public func record(_ intents: [ExactDuplicateMergeIntent]) -> Bool {
        update { pending in
            var occupied: [String: Set<String>] = [:]
            for intent in pending { occupied[intent.volumeID, default: []].formUnion(intent.links) }
            for intent in intents {
                let links = intent.links
                guard occupied[intent.volumeID, default: []].isDisjoint(with: links) else { return false }
                occupied[intent.volumeID, default: []].formUnion(links)
            }
            pending += intents
            return true
        }
    }

    public func updateRecoveryEvidence(
        from previous: ExactDuplicateMergeIntent, to current: ExactDuplicateMergeIntent
    ) -> Bool {
        let rewriteEvidence = previous == current && current.recoveryReadPending == true
        return update(rewriteEvidence: rewriteEvidence) { pending in
            guard let index = pending.firstIndex(of: previous), current.key == previous.key else { return false }
            pending[index] = current
            return true
        }
    }

    public func recordIncompleteRecovery(
        from previous: ExactDuplicateMergeIntent, to current: ExactDuplicateMergeIntent
    ) -> Bool {
        updateRecoveryEvidence(from: previous, to: current)
    }

    public func clear(_ intents: [ExactDuplicateMergeIntent]) -> Bool {
        update { pending in
            pending.removeAll { intents.contains($0) }
            return true
        }
    }

    private enum Read {
        /// No file: no merge waits.
        case absent
        case decoded([ExactDuplicateMergeIntent])
        /// The file was read and does not decode.
        case damaged
        /// The file could not be read. It can hold intents.
        case unavailable

        var intents: [ExactDuplicateMergeIntent]? {
            switch self {
            case .absent: []
            case .decoded(let intents): intents
            case .damaged, .unavailable: nil
            }
        }
    }

    /// Reads the file directly: a failed lookup of `fileExists` also reports a missing file.
    private func read() -> Read {
        let legacy = read(url)
        let evidence = read(evidenceURL)
        guard let intents = legacy.intents else { return legacy }
        guard let enriched = evidence.intents else { return evidence }
        // Both records can survive a crash between writes. Evidence always wins for the same intent.
        let projected = Set(enriched.map(\.key))
        let overlap = intents.filter { projected.contains($0.key) }
        guard overlap.allSatisfy({ plain in enriched.contains { $0.withoutRecoveryEvidence == plain } }) else {
            return .damaged
        }
        let replacements = Dictionary(enriched.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let savedKeys = Set(intents.map(\.key))
        return .decoded(intents.map { replacements[$0.key] ?? $0 } + enriched.filter { !savedKeys.contains($0.key) })
    }

    private func read(_ url: URL) -> Read {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return Self.isMissingFile(error) ? .absent : .unavailable
        }
        guard let intents = try? JSONDecoder().decode([ExactDuplicateMergeIntent].self, from: data) else {
            return .damaged
        }
        return .decoded(intents)
    }

    private static func isMissingFile(_ error: any Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain,
            [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code)
        {
            return true
        }
        return error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)
    }

    /// Writes only after a read that found no file or decoded it, so a failed read never replaces pending intents.
    private func update(rewriteEvidence: Bool = false, _ change: (inout [ExactDuplicateMergeIntent]) -> Bool) -> Bool {
        Self.lock.withLock {
            guard var intents = read().intents else { return false }
            let before = intents
            guard change(&intents) else { return false }
            guard rewriteEvidence || intents != before else { return true }
            let records = intents.map(\.withoutRecoveryEvidence)
            let evidence = intents.filter { $0.recoveryRequirements != nil }
            let beforeRecords = before.map(\.withoutRecoveryEvidence)
            let beforeEvidence = before.filter { $0.recoveryRequirements != nil }
            // Persist new evidence before allowing trash or restore. Clear the compatibility record before
            // clearing the evidence so an interrupted clear still leaves the stronger record.
            if evidence.count < beforeEvidence.count {
                return (records == beforeRecords || write(records, to: url)) && write(evidence, to: evidenceURL)
            }
            return ((!rewriteEvidence && evidence == beforeEvidence) || write(evidence, to: evidenceURL))
                && (records == beforeRecords || write(records, to: url))
        }
    }

    private func write(_ intents: [ExactDuplicateMergeIntent], to url: URL) -> Bool {
        guard !intents.isEmpty else {
            do {
                try fileSystem.remove(url)
                return true
            } catch {
                return Self.isMissingFile(error)
            }
        }
        guard let data = try? JSONEncoder().encode(intents) else { return false }
        return (try? fileSystem.replace(url, with: data)) != nil
    }
}

extension ExactDuplicateMergeIntent {
    fileprivate var withoutRecoveryEvidence: Self {
        var copy = self
        copy.recoveryRequirements = nil
        copy.recoveryRequiresOriginals = nil
        copy.recoveryReadPending = nil
        return copy
    }
}
