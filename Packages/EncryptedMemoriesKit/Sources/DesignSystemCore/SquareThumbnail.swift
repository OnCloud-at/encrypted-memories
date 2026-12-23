import MediaFeedCore
import PhotosCore
import SwiftUI

/// One photo as a square from the existing thumbnail feed. A thumbnail that cannot load keeps the calm placeholder of
/// the library grid. The caller sets the shape.
public struct SquareThumbnail: View {
    private let uid: PhotoUID
    private let feed: ThumbnailFeedCore
    private let side: CGFloat

    @State private var image: CGImage?

    public init(uid: PhotoUID, feed: ThumbnailFeedCore, side: CGFloat) {
        self.uid = uid
        self.feed = feed
        self.side = side
    }

    public var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image = image ?? feed.memoryDecoded(for: uid)?.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            }
        }
        .frame(width: side, height: side)
        .task(id: uid) {
            if let cached = feed.memoryDecoded(for: uid)?.image {
                image = cached
                return
            }
            image = nil
            let decoded = await feed.decoded(for: uid)?.image
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.15)) { image = decoded }
        }
    }
}
