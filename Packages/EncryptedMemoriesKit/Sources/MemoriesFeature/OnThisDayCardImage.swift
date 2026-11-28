import DesignSystemCore
import MediaFeedCore
import PhotosCore
import SwiftUI

/// One card's photo from the existing thumbnail feed. A thumbnail that cannot load keeps the calm placeholder of the
/// library grid; the card still opens, plays and reveals.
struct OnThisDayCardImage: View {
    let uid: PhotoUID
    let thumbnails: ThumbnailFeedCore
    let side: CGFloat

    @State private var image: CGImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            }
        }
        .frame(width: side, height: side)
        .clipShape(.rect(cornerRadius: OnThisDayMotion.cardCornerRadius))
        .task(id: uid) {
            if let cached = thumbnails.memoryDecoded(for: uid)?.image {
                image = cached
                return
            }
            image = nil
            let decoded = await thumbnails.decoded(for: uid)?.image
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.15)) { image = decoded }
        }
    }
}
