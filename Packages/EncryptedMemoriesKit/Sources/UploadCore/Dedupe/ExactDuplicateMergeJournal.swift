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

    struct RecoveryRequirements: Codable, Equatable, Sendable {
        struct File: Codable, Hashable, Sendable {
            let link: String
            let hash: String
        }

        var files: Set<File> = []
        var tags: Set<Int> = []
        var albums: Set<SeriesAlbumReference> = []
        var storedDetails: Set<Data> = []
        var visibleDetails: Set<Data> = []
        var isShared = false

        mutating func include(_ other: Self) {
            files.formUnion(other.files)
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

    /// One intent for each group: the kept photo and the content of the group.
    var key: String { kept + "|" + contentHash }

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
    func updateRecoveryEvidence(from previous: ExactDuplicateMergeIntent, to current: ExactDuplicateMergeIntent) -> Bool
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

/// The journal of the account in one small JSON file, `fileName`, next to the upload manifest. A sign-out removes it
/// with the account's other files. Each call reads the file again, so two stores of one file agree.
public final class ExactDuplicateMergeJournalFileStore: ExactDuplicateMergeJournaling {
    public static let fileName = "exact-duplicate-merge-intents-v1.json"

    /// Serializes the writes of every store in the process.
    private static let lock = NSLock()
    private let url: URL
    /// Writes and removes the file. Reads and the move aside of a damaged file use the file manager.
    private let fileSystem: any DurableFileSystem

    public init(accountDataDirectory: URL, fileSystem: any DurableFileSystem = LocalDurableFileSystem()) {
        url = accountDataDirectory.appendingPathComponent(Self.fileName)
        self.fileSystem = fileSystem
    }

    public func pendingMerges() -> [ExactDuplicateMergeIntent]? {
        Self.lock.withLock { read().intents }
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
        update { pending in
            guard let index = pending.firstIndex(of: previous), current.key == previous.key else { return false }
            pending[index] = current
            return true
        }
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
    private func update(_ change: (inout [ExactDuplicateMergeIntent]) -> Bool) -> Bool {
        Self.lock.withLock {
            guard var intents = read().intents else { return false }
            let before = intents
            guard change(&intents) else { return false }
            guard intents != before else { return true }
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
}
