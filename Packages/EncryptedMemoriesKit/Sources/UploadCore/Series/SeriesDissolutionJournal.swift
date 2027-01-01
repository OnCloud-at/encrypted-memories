import Foundation
import PhotosCore

/// Durable progress of one burst selection. A confirmed copy can be reused after a restart.
public struct SeriesDissolutionJournal: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable {
        /// At least one favorite may still lack its standalone copy. The series is untouched.
        case copyingFavorites
        /// A previous version intended to move the series. Only its local record can be removed.
        case trashingSeries
    }

    public struct Favorite: Codable, Sendable, Equatable {
        public let memberUID: PhotoUID
        /// The standalone photo that holds this favorite's original bytes. Nil until it is confirmed.
        public var copyUID: PhotoUID?
        /// True once the copy carries Proton's favorite tag. The tag is written once per copy.
        public var favoriteTagAdded: Bool
        /// Albums of the own library that already contain the copy. One entry per confirmed album write.
        public var addedAlbumIDs: [String]

        public init(
            memberUID: PhotoUID,
            copyUID: PhotoUID? = nil,
            favoriteTagAdded: Bool = false,
            addedAlbumIDs: [String] = []
        ) {
            self.memberUID = memberUID
            self.copyUID = copyUID
            self.favoriteTagAdded = favoriteTagAdded
            self.addedAlbumIDs = addedAlbumIDs
        }

        // An app update can meet a journal that an older build wrote without the carry-over fields.
        // Their absence means "nothing carried over yet", which is the safe state for a resume.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            memberUID = try container.decode(PhotoUID.self, forKey: .memberUID)
            copyUID = try container.decodeIfPresent(PhotoUID.self, forKey: .copyUID)
            favoriteTagAdded = try container.decodeIfPresent(Bool.self, forKey: .favoriteTagAdded) ?? false
            addedAlbumIDs = try container.decodeIfPresent([String].self, forKey: .addedAlbumIDs) ?? []
        }
    }

    public let seriesMainUID: PhotoUID
    /// Known members, including the main photo. None of them can be the standalone copy.
    /// A retry or a server read can add a member that the caller did not know.
    public var seriesUIDs: [PhotoUID]
    public var favorites: [Favorite]
    public var phase: Phase

    public init(
        seriesMainUID: PhotoUID,
        seriesUIDs: [PhotoUID],
        favorites: [Favorite],
        phase: Phase = .copyingFavorites
    ) {
        self.seriesMainUID = seriesMainUID
        self.seriesUIDs = seriesUIDs
        self.favorites = favorites
        self.phase = phase
    }

    public var confirmedFavoriteCount: Int { favorites.count { $0.copyUID != nil } }
    public var allFavoritesConfirmed: Bool { favorites.allSatisfy { $0.copyUID != nil } }
}

/// Persistence seam of the dissolution journal. `save` must be atomic and durable before it returns.
public protocol SeriesDissolutionJournalStore: Sendable {
    func journal(forSeries mainUID: PhotoUID) throws -> SeriesDissolutionJournal?
    func save(_ journal: SeriesDissolutionJournal) throws
    func remove(forSeries mainUID: PhotoUID) throws
    /// The host discards only obsolete moves at activation. A copy waits for a new selection.
    func pendingJournals() throws -> [SeriesDissolutionJournal]
}

/// One JSON file per series in the account data directory, replaced atomically. The sign-out purge removes
/// the directory with the rest of the account data. A file holds node identifiers only, never names or bytes.
public struct SeriesDissolutionJournalFileStore: SeriesDissolutionJournalStore {
    public static let directoryName = "series-dissolution"

    private let files: PhotoJournalDirectory

    public init(accountDataDirectory: URL, fileSystem: any DurableFileSystem = LocalDurableFileSystem()) {
        files = PhotoJournalDirectory(
            accountDataDirectory: accountDataDirectory, name: Self.directoryName, fileSystem: fileSystem)
    }

    public func journal(forSeries mainUID: PhotoUID) throws -> SeriesDissolutionJournal? {
        guard let data = try files.data(for: mainUID) else { return nil }
        return try JSONDecoder().decode(SeriesDissolutionJournal.self, from: data)
    }

    public func save(_ journal: SeriesDissolutionJournal) throws {
        try files.save(JSONEncoder().encode(journal), for: journal.seriesMainUID)
    }

    public func remove(forSeries mainUID: PhotoUID) throws {
        try files.remove(for: mainUID)
    }

    /// A file that cannot be read or decoded throws.
    public func pendingJournals() throws -> [SeriesDissolutionJournal] {
        try files.allData().map { try JSONDecoder().decode(SeriesDissolutionJournal.self, from: $0) }
    }
}
