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

    /// `needsLoad` starts a load again when memory pressure dropped the image.
    private struct LoadKey: Equatable {
        let uid: PhotoUID?
        let revision: UInt64
        let needsLoad: Bool
    }

    public var body: some View {
        _ = loads
        let image = uid.flatMap { feed?.memoryDecoded(for: $0)?.image }
        let needsLoad =
            image == nil || uid.map { feed?.decodedNeedsSharperSource($0, forPixels: pixels) == true } == true
        return Rectangle()
            .fill(tint.opacity(0.12))
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else if uid == nil || feed == nil || unavailable == uid, redactionReasons.isEmpty {
                    Image(systemName: fallbackSystemImage).font(.title3).foregroundStyle(tint)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .accessibilityHidden(true)
            .onGeometryChange(for: Int.self) { [displayScale] in
                Int(max($0.size.width, $0.size.height) * displayScale)
            } action: {
                pixels = $0
            }
            .task(id: LoadKey(uid: uid, revision: revision, needsLoad: needsLoad)) {
                guard needsLoad, let uid, let feed else { return }
                guard await feed.visibleDecoded(for: uid) != nil else {
                    if !Task.isCancelled { unavailable = uid }
                    return
                }
                if feed.decodedNeedsSharperSource(uid, forPixels: pixels) {
                    _ = await feed.warmDecoded(
                        [ThumbnailRequest(uid: uid, pixelSize: pixels)], priority: .visibleNow, limit: 1)
                }
                loads &+= 1
            }
    }
}
