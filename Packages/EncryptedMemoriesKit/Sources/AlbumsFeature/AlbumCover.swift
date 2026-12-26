import MediaFeedCore
import PhotosCore
import SwiftUI

/// The cover of an album, or a symbol when it has none, on every platform. The host sets the size.
///
/// The shared decoded tier of the feed owns the images, within its bounded budget that shrinks under memory pressure.
/// The view reads from that tier when it draws and keeps no image, so many albums cost no more memory than one grid.
public struct AlbumCover: View {
    private let uid: PhotoUID?
    private let fallbackSystemImage: String
    private let tint: Color
    private let cornerRadius: CGFloat
    private let feed: ThumbnailFeedCore?
    private let revision: UInt64
    /// Counts the loads, so the view draws again after one.
    @State private var loads = 0
    /// The longer side in pixels. A large cover asks for a sharper image than the grid keeps.
    @State private var pixels = 0
    /// A lazy grid keeps the covers that it showed before. Off screen, a cover lets go of its image.
    @State private var isOnScreen = true
    /// The cover whose load ended without an image.
    @State private var unavailable: PhotoUID?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.redactionReasons) private var redactionReasons

    /// A new `revision` loads a cover again that the feed refused before.
    public init(
        uid: PhotoUID?, fallbackSystemImage: String, tint: Color, cornerRadius: CGFloat, feed: ThumbnailFeedCore?,
        revision: UInt64
    ) {
        self.uid = uid
        self.fallbackSystemImage = fallbackSystemImage
        self.tint = tint
        self.cornerRadius = cornerRadius
        self.feed = feed
        self.revision = revision
    }

    /// `isMissing` starts a load again when memory pressure dropped the image.
    private struct LoadKey: Equatable {
        let uid: PhotoUID?
        let revision: UInt64
        let isMissing: Bool
        let isTooSmall: Bool
    }

    /// No image is on its way: there is no cover photo, it has no thumbnail, or the feed may not read it.
    private var hasNoImage: Bool {
        guard let uid, let feed else { return true }
        return unavailable == uid || !feed.mayRead(uid)
    }

    public var body: some View {
        _ = loads
        let image = isOnScreen ? uid.flatMap { feed?.memoryDecoded(for: $0)?.image } : nil
        let isTooSmall = uid.map { feed?.decodedNeedsSharperSource($0, forPixels: pixels) == true } == true
        return Rectangle()
            .fill(tint.opacity(0.12))
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else if hasNoImage, redactionReasons.isEmpty {
                    Image(systemName: fallbackSystemImage).font(.title3).foregroundStyle(tint)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .accessibilityHidden(true)
            .onAppear { isOnScreen = true }
            .onDisappear { isOnScreen = false }
            .onGeometryChange(for: Int.self) { [displayScale] in
                Int(max($0.size.width, $0.size.height) * displayScale)
            } action: {
                pixels = $0
            }
            .task(id: LoadKey(uid: uid, revision: revision, isMissing: image == nil, isTooSmall: isTooSmall)) {
                // `revision` changes when the feed may read other photos, so a refused cover does not wait here.
                guard image == nil || isTooSmall, let uid, let feed, feed.mayRead(uid) else { return }
                guard await feed.visibleDecoded(for: uid) != nil else {
                    if !Task.isCancelled { unavailable = uid }
                    return
                }
                if feed.decodedNeedsSharperSource(uid, forPixels: pixels) {
                    // The visible priority belongs to the photo grid; its request would replace the grid's own.
                    _ = await feed.warmDecoded(
                        [ThumbnailRequest(uid: uid, pixelSize: pixels)], priority: .zoomAnchorAndFocusRow, limit: 1)
                }
                loads &+= 1
            }
    }
}
