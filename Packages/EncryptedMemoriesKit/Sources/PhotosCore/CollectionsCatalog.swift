/// One section of Collections. The case order is the order that every platform shows.
public enum CollectionsSection: CaseIterable, Hashable, Sendable {
    case top, albums, sharedWithMe, smartCollections, mediaTypes, utilities

    /// The header; nil for the first section, which needs none.
    public var title: String? {
        switch self {
        case .top: nil
        case .albums: L10n.string("collections.section_albums")
        case .sharedWithMe: L10n.string("collections.section_shared_with_me")
        case .smartCollections: L10n.string("smartcollections.section")
        case .mediaTypes: L10n.string("collections.section_media_types")
        case .utilities: L10n.string("collections.section_utilities")
        }
    }
}

/// What Collections shows, decided once for every platform. A host renders the sections in order: the fixed routes from
/// `routes(in:)`, and in `albums` and `sharedWithMe` the albums of the account.
public struct CollectionsCatalog: Equatable, Sendable {
    private let showsAlbums: Bool
    private let showsSharedAlbums: Bool
    /// Smart Search is off and can be turned on, so its section holds one row that leads to the setting.
    public let offersSmartSearch: Bool
    private let smartCollections: [SmartCollectionID]
    /// The number of known duplicates; nil while the account cannot merge them, and then the route is absent.
    private let duplicateCount: Int?
    private let showsLibrary: Bool
    private let showsMap: Bool
    private let showsPeople: Bool

    /// A host without tabs passes `showsLibrary`, and `showsMap` while the map is on, so that both have a place here.
    public init(
        showsAlbums: Bool, showsSharedAlbums: Bool, smartCollections: [SmartCollectionID], offersSmartSearch: Bool,
        duplicateCount: Int?, showsPeople: Bool = false, showsLibrary: Bool = false, showsMap: Bool = false
    ) {
        self.showsAlbums = showsAlbums
        self.showsSharedAlbums = showsSharedAlbums
        self.smartCollections = smartCollections
        self.offersSmartSearch = offersSmartSearch
        self.duplicateCount = duplicateCount
        self.showsLibrary = showsLibrary
        self.showsMap = showsMap
        self.showsPeople = showsPeople
    }

    /// The sections that hold something to open or use. The fixed routes always exist, so the list is never empty.
    public var sections: [CollectionsSection] {
        CollectionsSection.allCases.filter { section in
            switch section {
            case .albums: showsAlbums
            case .sharedWithMe: showsSharedAlbums
            case .smartCollections: !smartCollections.isEmpty || offersSmartSearch
            case .top, .mediaTypes, .utilities: true
            }
        }
    }

    public static let mediaTypeRoutes = PhotoTag.allCases.filter { $0 != .favorites }.map(PhotoFilter.tag)

    public func routes(in section: CollectionsSection) -> [PhotoFilter] {
        switch section {
        case .top:
            (showsLibrary ? [.all] : []) + [.tag(.favorites)] + (showsPeople ? [.people] : [])
                + (showsMap ? [.map] : [])
        case .albums, .sharedWithMe: []
        case .smartCollections: smartCollections.map(PhotoFilter.smartCollection)
        case .mediaTypes: Self.mediaTypeRoutes
        case .utilities: duplicateCount == nil ? [.trash] : [.duplicates, .trash]
        }
    }

    /// The number next to a route; 0 shows none.
    public func badge(for route: PhotoFilter) -> Int {
        route == .duplicates ? duplicateCount ?? 0 : 0
    }
}
