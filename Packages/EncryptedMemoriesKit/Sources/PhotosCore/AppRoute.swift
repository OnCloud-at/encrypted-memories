import Foundation

/// A place in the app that a Shortcuts action or a link opens. Opening a route only changes what the app shows;
/// it never changes data.
public enum AppRoute: Hashable, Sendable {
    case library
    /// The library with its On This Day area open.
    case onThisDay
    /// A photo that a widget showed, by the opaque token of its link; an unknown token opens the On This Day area.
    case onThisDayPhoto(token: String)
    /// A built-in collection, identified by its stable slug, never by its localized title.
    case collection(PhotoTag)
    /// The privacy settings page that holds the Widgets switch. The link carries no photo identity.
    case privacySettings

    /// The library route this route shows; nil for a route that shows no library.
    public var photoFilter: PhotoFilter? {
        switch self {
        case .library, .onThisDay, .onThisDayPhoto: .all
        case .collection(let tag): .tag(tag)
        case .privacySettings: nil
        }
    }
}

/// The app-specific link format for `AppRoute`. Another app or a web page can open a link, so the parser is
/// strict: anything outside the grammar below is ignored.
///
/// Grammar: `encryptedmemories://library`, `encryptedmemories://onthisday`,
/// `encryptedmemories://onthisday/<token>`, `encryptedmemories://collection/<slug>` and
/// `encryptedmemories://settings/privacy`. A token has exactly `OnThisDayLinkToken.length` bytes of the base64url
/// alphabet. The scheme is case-insensitive; everything else, the token too, is exact. A link has no user, password,
/// port, query, fragment, percent-encoding, trailing slash or empty path component.
public enum AppRouteURL {
    /// The URL scheme both apps register.
    public static let scheme = "encryptedmemories"

    private static let schemeSeparator = "://"
    private static let collectionPrefix = "collection/"
    private static let onThisDayPrefix = "onthisday/"
    private static let privacySettingsPath = "settings/privacy"
    private static let longestLink =
        "\(scheme)\(schemeSeparator)".utf8.count
        + max(
            collectionPrefix.utf8.count + PhotoTag.allCases.map { slug(for: $0).utf8.count }.max()!,
            onThisDayPrefix.utf8.count + OnThisDayLinkToken.length, privacySettingsPath.utf8.count)

    public static func route(from url: URL) -> AppRoute? {
        let text = url.absoluteString
        guard text.utf8.count <= longestLink,
            let separator = text.range(of: schemeSeparator),
            text[..<separator.lowerBound].lowercased() == scheme
        else { return nil }
        let path = text[separator.upperBound...]
        if path == "library" { return .library }
        if path == "onthisday" { return .onThisDay }
        if path == privacySettingsPath { return .privacySettings }
        if path.hasPrefix(onThisDayPrefix) {
            let token = path.dropFirst(onThisDayPrefix.count)
            guard OnThisDayLinkToken.isValid(token) else { return nil }
            return .onThisDayPhoto(token: String(token))
        }
        guard path.hasPrefix(collectionPrefix) else { return nil }
        let collection = path.dropFirst(collectionPrefix.count)
        return PhotoTag.allCases.first { slug(for: $0) == collection }.map(AppRoute.collection)
    }

    /// The link that opens `route`.
    public static func url(for route: AppRoute) -> URL {
        let path =
            switch route {
            case .library: "library"
            case .onThisDay: "onthisday"
            case .onThisDayPhoto(let token): onThisDayPrefix + token
            case .collection(let tag): collectionPrefix + slug(for: tag)
            case .privacySettings: privacySettingsPath
            }
        return URL(string: "\(scheme)\(schemeSeparator)\(path)")!
    }

    /// The stable link name of a built-in collection. It never changes with a rename or a translation.
    public static func slug(for tag: PhotoTag) -> String {
        switch tag {
        case .favorites: "favorites"
        case .screenshots: "screenshots"
        case .videos: "videos"
        case .livePhotos: "live-photos"
        case .motionPhotos: "motion-photos"
        case .selfies: "selfies"
        case .portraits: "portraits"
        case .bursts: "bursts"
        case .panoramas: "panoramas"
        case .raw: "raw"
        }
    }
}
