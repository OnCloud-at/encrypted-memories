import PhotosCore

/// The collection that opened a viewer. Platform hosts supply only this context; the shared policy decides
/// which destructive mutation is truthful for the current item.
public enum ViewerCollectionContext: Equatable, Sendable {
    case library
    case trash
    /// An album another account shares. Its photos live on that account's volume, so the viewer never
    /// trashes or favorites them; it can only save copies to the account's own library.
    case sharedAlbum

    /// Maps every library route in one shared place. Albums, smart collections, Map and the main timeline
    /// all mutate like the library; Recently Deleted restores instead of trashing again.
    public init(filter: PhotoFilter) {
        switch filter {
        case .trash: self = .trash
        case .sharedAlbum: self = .sharedAlbum
        default: self = .library
        }
    }

    /// Favorites are a tag on the account's own photos. Shared photos cannot carry it.
    public var allowsFavorites: Bool { self != .sharedAlbum }

    public func allowsSimilarPhotos(inGroup: Bool, showingOriginal: Bool) -> Bool {
        self == .library && !inGroup && !showingOriginal
    }
}

public enum ViewerMutationAction: Equatable, Sendable {
    case moveToTrash
    case restore
    /// Copies the shared photo into the account's own library. The shared original is unchanged.
    case saveToLibrary
}

/// A filmstrip can contain independent photos as well as related frames. An edit's display variant never enters.
public struct ViewerMutationPolicy {
    public let trashItem: PhotoItem?
    public let libraryItem: PhotoItem
    private let burstStatus: BurstSelectionModel.ReadStatus
    private let frames: [PhotoItem]

    public init(
        page: PhotoItem, burst: BurstSelectionModel, belongsToPage: Bool = true, selected: PhotoItem? = nil,
        isPage: (PhotoUID) -> Bool = { _ in false }
    ) {
        frames = belongsToPage ? burst.items : []
        burstStatus = burst.readStatus(for: page, belongsToPage: belongsToPage)
        let photo = selected ?? page
        libraryItem = photo
        trashItem = photo.uid == page.uid || isPage(photo.uid) ? photo : (photo.burstParentUID == page.uid ? page : nil)
    }

    public var needsBurstReread: Bool { burstStatus == .failed }
    public var moveToTrashItem: PhotoItem? { burstStatus == .ready ? trashItem : nil }
    public var canRequestMoveToTrash: Bool { moveToTrashItem != nil || needsBurstReread }

    public var burstMessage: String? {
        guard let uid = moveToTrashItem?.uid, frames.contains(where: { $0.burstParentUID == uid }) else { return nil }
        return L10n.string("trash.whole_burst")
    }

    public static func action(for context: ViewerCollectionContext) -> ViewerMutationAction {
        switch context {
        case .library: .moveToTrash
        case .trash: .restore
        case .sharedAlbum: .saveToLibrary
        }
    }
}
