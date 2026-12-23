import MediaFeedCore
import PhotosCore
import SwiftUI

/// The cover of an album, or a symbol while there is none, on every platform. The host sets the size.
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

    /// A new `revision` loads a cover again that the feed could not serve before.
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

    /// `isMissing` starts a load again when memory pressure dropped the image. A load without a result leaves the key
    /// as it is, so it does not repeat.
    private struct LoadKey: Equatable {
        let uid: PhotoUID?
        let revision: UInt64
        let isMissing: Bool
    }

    public var body: some View {
        _ = loads
        let image = uid.flatMap { feed?.memoryDecoded(for: $0)?.image }
        return Rectangle()
            .fill(tint.opacity(0.12))
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: fallbackSystemImage).font(.title3).foregroundStyle(tint)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .task(id: LoadKey(uid: uid, revision: revision, isMissing: image == nil)) {
                guard image == nil, let uid, await feed?.decoded(for: uid) != nil else { return }
                loads &+= 1
            }
    }
}
