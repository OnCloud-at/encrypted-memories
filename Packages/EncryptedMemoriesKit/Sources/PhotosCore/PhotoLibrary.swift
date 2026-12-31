import Foundation

/// Proton's built-in photo tags (server-side smart filters). Raw values are the API's PhotoTag enum.
public enum PhotoTag: Int, Sendable, CaseIterable, Codable {
    case favorites = 0
    case screenshots = 1
    case videos = 2
    case livePhotos = 3
    case motionPhotos = 4
    case selfies = 5
    case portraits = 6
    case bursts = 7
    case panoramas = 8
    case raw = 9

    public var title: String {
        switch self {
        case .favorites: L10n.string("tag.favorites")
        case .screenshots: L10n.string("tag.screenshots")
        case .videos: L10n.string("tag.videos")
        case .livePhotos: L10n.string("tag.live_photos")
        case .motionPhotos: L10n.string("tag.motion")
        case .selfies: L10n.string("tag.selfies")
        case .portraits: L10n.string("tag.portraits")
        case .bursts: L10n.string("tag.bursts")
        case .panoramas: L10n.string("tag.panoramas")
        case .raw: L10n.string("tag.raw")
        }
    }

    public var systemImage: String {
        switch self {
        case .favorites: "heart"
        case .screenshots: "camera.viewfinder"
        case .videos: "video"
        case .livePhotos: "livephoto"
        case .motionPhotos: "livephoto.play"  // was "circle.motionlines" - not a real SF Symbol, so it rendered blank
        case .selfies: "person.crop.square"
        case .portraits: "person.fill"
        case .bursts: "square.stack.3d.down.right"
        case .panoramas: "pano"
        case .raw: "r.square"
        }
    }
}

/// What the grid is currently showing - the whole library, a smart-filter tag, an album, or trash.
public enum PhotoFilter: Equatable, Hashable, Sendable {
    case all
    case tag(PhotoTag)
    /// Every album of the account - no timeline load; the screen shows the covers instead.
    case albums
    /// Every album that others share with the account - no timeline load, like `albums`.
    case sharedAlbums
    case album(id: String, title: String)
    /// A read-only album shared with the account. Lossless volume + node identity because the album lives on
    /// another user's volume; contents come from the SDK, never from the owned-volume HTTP album route.
    case sharedAlbum(volumeID: String, nodeID: String, title: String)
    /// The library photos that the on-device analysis found for one collection.
    case smartCollection(SmartCollectionID)
    case people
    case person(Int64)
    case trash
    /// The whole-library Map view - no timeline load; the detail shows the map instead.
    case map
    /// Groups of exact copies - no timeline load; the detail shows the Duplicates screen instead.
    case duplicates

    /// True for routes whose items live on another account's volume. Every mutation (trash, favorite,
    /// album membership, cover) targets the owned volume and must stay hidden on these routes.
    public var isReadOnly: Bool {
        if case .sharedAlbum = self { return true }
        return false
    }

    public var smartCollection: SmartCollectionID? {
        if case .smartCollection(let id) = self { return id }
        return nil
    }

    public func isUnavailableSmartCollection(in available: [SmartCollectionID]) -> Bool {
        smartCollection.map { !available.contains($0) } ?? false
    }

    public var personID: Int64? {
        if case .person(let id) = self { return id }
        return nil
    }

    public var needsSmartSearch: Bool { self == .people || personID != nil || smartCollection != nil }

    /// Whether selecting this route should load timeline sections into the Metal grid.
    public var hasTimeline: Bool {
        switch self {
        case .albums, .sharedAlbums, .map, .duplicates, .people: false
        default: true
        }
    }
}

/// Shared empty-state copy for every timeline route. Platform views own only the native
/// presentation surface; the text and symbolic image live here so macOS, iOS and iPadOS cannot drift.
public struct PhotoFilterEmptyStateCopy: Equatable, Sendable {
    public let title: String
    public let description: String
    public let systemImage: String

    public init(title: String, description: String, systemImage: String) {
        self.title = title
        self.description = description
        self.systemImage = systemImage
    }
}

public extension PhotoFilter {
    /// The name of the route in lists and in its navigation bar.
    var title: String {
        switch self {
        case .all: L10n.string("library.view_all_photos")
        case .tag(let tag): tag.title
        case .albums: L10n.string("collections.section_albums")
        case .sharedAlbums: L10n.string("collections.section_shared_with_me")
        case .album(_, let title), .sharedAlbum(_, _, let title): title
        case .people, .person: L10n.string("people.title")
        case .smartCollection(let id): id.title
        case .trash: L10n.string("collections.trash")
        case .map: L10n.string("collections.map")
        case .duplicates: L10n.string("duplicates.title")
        }
    }

    var systemImage: String {
        switch self {
        case .all: "photo.on.rectangle.angled"
        case .tag(let tag): tag.systemImage
        case .albums, .sharedAlbums, .album, .sharedAlbum: "rectangle.stack"
        case .people, .person: "person.2"
        case .smartCollection(let id): id.systemImage
        case .trash: "trash"
        case .map: "map"
        case .duplicates: "square.on.square"
        }
    }

    /// Names the entry of the route in Collections for UI tests; empty for a route that none opens.
    var entryIdentifier: String {
        switch self {
        case .albums: "collections.seeAllAlbums"
        case .sharedAlbums: "collections.seeAllSharedAlbums"
        case .people: "people.entry"
        case .duplicates: "duplicates.entry"
        case .smartCollection(let id): "smartcollections.\(id.rawValue)"
        default: ""
        }
    }

    var emptyStateCopy: PhotoFilterEmptyStateCopy {
        switch self {
        case .all:
            PhotoFilterEmptyStateCopy(
                title: L10n.string("empty.no_photos_title"),
                description: L10n.string("empty.no_photos_description"),
                systemImage: systemImage
            )
        case .tag(.favorites):
            PhotoFilterEmptyStateCopy(
                title: L10n.string("empty.filter_title \(title)"),
                description: L10n.string("empty.filter_description"),
                systemImage: systemImage
            )
        case .albums, .sharedAlbums, .album, .sharedAlbum:
            PhotoFilterEmptyStateCopy(
                title: L10n.string("empty.album_title"),
                description: L10n.string("empty.album_description"),
                systemImage: systemImage
            )
        case .tag, .smartCollection, .people, .person:
            PhotoFilterEmptyStateCopy(
                title: title,
                description: L10n.string("smartcollections.empty_description"),
                systemImage: systemImage
            )
        case .trash:
            PhotoFilterEmptyStateCopy(
                title: L10n.string("empty.trash_title"),
                description: L10n.string("empty.trash_description"),
                systemImage: systemImage
            )
        case .map:
            PhotoFilterEmptyStateCopy(
                title: L10n.string("empty.filter_title \(L10n.string("map.cluster_title"))"),
                description: L10n.string("empty.filter_description"),
                systemImage: systemImage
            )
        case .duplicates:
            PhotoFilterEmptyStateCopy(
                title: L10n.string("duplicates.none_title"),
                description: L10n.string("duplicates.none_message"),
                systemImage: systemImage
            )
        }
    }
}

public struct FavoriteMutationError: LocalizedError, Sendable, Equatable {
    public let succeeded: Set<PhotoUID>
    public let failed: Set<PhotoUID>
    public let diagnosticMessage: String

    public init(succeeded: Set<PhotoUID>, failed: Set<PhotoUID>, diagnosticMessage: String) {
        self.succeeded = succeeded
        self.failed = failed
        self.diagnosticMessage = diagnosticMessage
    }

    public var errorDescription: String? {
        L10n.string("error.favorite_update_failed")
    }
}

/// Read + write of the favorites tag. Reads retain the Photos tag listing because the SDK does
/// not expose complete timeline tags; writes use one SDK `updatePhotos` batch and validate every
/// per-node result.
public protocol FavoritesProvider: Sendable {
    func favoriteUIDs() async throws -> Set<PhotoUID>
    func setFavorites(_ uids: [PhotoUID], _ favorite: Bool) async throws
}

public extension FavoritesProvider {
    func setFavorite(_ uid: PhotoUID, _ favorite: Bool) async throws {
        try await setFavorites([uid], favorite)
    }
}

/// Result of one "Save to Library" request. Every requested photo is either saved or failed.
public struct PhotoLibrarySaveResult: Sendable, Equatable {
    public let saved: Set<PhotoUID>
    public let failed: Set<PhotoUID>

    public init(saved: Set<PhotoUID>, failed: Set<PhotoUID>) {
        self.saved = saved
        self.failed = failed
    }

    /// Localized outcome for the banner or alert that follows the request.
    public var message: String {
        if failed.isEmpty {
            return saved.count == 1
                ? L10n.string("library.save_to_library_done_one")
                : L10n.string("library.save_to_library_done_many \(saved.count)")
        }
        return L10n.string("library.save_to_library_partial \(failed.count) \(saved.count + failed.count)")
    }
}

/// Copies photos from another account's shared album into the signed-in account's own photo library.
/// The backend also copies Live Photo and burst companions and reports one outcome per requested photo.
public protocol PhotoLibrarySaving: Sendable {
    func saveToLibrary(_ uids: [PhotoUID]) async throws -> PhotoLibrarySaveResult
}

/// Move photos to / restore from the Proton trash.
public protocol TrashProvider: Sendable {
    func trash(_ uids: [PhotoUID]) async throws
    func restore(_ uids: [PhotoUID]) async throws
    func emptyTrash() async throws
}

/// Optional backend capability: load a filtered/album timeline. Album catalog reads live in
/// AlbumCore's SDK-backed repository; tag/album contents retain the direct Photos endpoints because
/// the SDK omits Tags and RelatedPhotos needed for Live Photos and bursts.
public protocol PhotoLibraryProvider: Sendable {
    func timeline(filter: PhotoFilter) async throws -> [TimelineSection]
}
