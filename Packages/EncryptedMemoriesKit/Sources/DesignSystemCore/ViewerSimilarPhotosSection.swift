import MediaFeedCore
import PhotosCore
import SwiftUI

/// What a viewer needs to offer similar photos. The row reads it while it draws, so it follows the library and the index.
public struct SimilarPhotosSource {
    let library: @MainActor () -> TimelineSnapshot
    let isIndexComplete: @MainActor () -> Bool
    let find: @MainActor (PhotoUID, TimelineSnapshot) async -> [PhotoItem]

    /// `library` holds the photos that the row can show. `find` ranks the photos of a library that look like a photo.
    public init(
        library: @escaping @MainActor () -> TimelineSnapshot, isIndexComplete: @escaping @MainActor () -> Bool,
        find: @escaping @MainActor (PhotoUID, TimelineSnapshot) async -> [PhotoItem]
    ) {
        self.library = library
        self.isIndexComplete = isIndexComplete
        self.find = find
    }
}

/// The photos that look like the open one, as a row in the viewer's Info on every platform. It shows nothing until there
/// is a match, so a photo without similar photos and Smart Search that is off look the same.
public struct ViewerSimilarPhotosSection: View {
    private static let side: CGFloat = 84
    /// Paging with the Info open starts a query only for a photo that stays on screen this long.
    private static let settleTime = Duration.milliseconds(400)

    private let uid: PhotoUID
    private let feed: ThumbnailFeedCore
    private let source: SimilarPhotosSource
    private let onOpen: (PhotoItem, [PhotoItem]) -> Void

    struct Answer {
        let uid: PhotoUID
        let matches: [PhotoItem]

        /// The matches of `uid` that `library` still holds; a photo that left it, also on another device, is gone.
        func shown(for uid: PhotoUID, in library: TimelineSnapshot) -> [PhotoItem] {
            self.uid == uid ? matches.filter { library.index(of: $0.uid) != nil } : []
        }
    }

    private struct Query: Equatable {
        let uid: PhotoUID
        let isIndexComplete: Bool
    }

    @State private var answer: Answer?

    /// `onOpen` gets the match that the person chose and all shown matches in their order.
    public init(
        uid: PhotoUID, feed: ThumbnailFeedCore, source: SimilarPhotosSource,
        onOpen: @escaping (PhotoItem, [PhotoItem]) -> Void
    ) {
        self.uid = uid
        self.feed = feed
        self.source = source
        self.onOpen = onOpen
    }

    public var body: some View {
        let matches = answer?.shown(for: uid, in: source.library()) ?? []
        let query = Query(uid: uid, isIndexComplete: source.isIndexComplete())
        VStack(alignment: .leading, spacing: 10) {
            if !matches.isEmpty {
                Text(L10n.string("infopanel.similar_photos"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .accessibilityAddTraits(.isHeader)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(matches, id: \.uid) { match in
                            Button {
                                onOpen(match, matches)
                            } label: {
                                SquareThumbnail(uid: match.uid, feed: feed, side: Self.side)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    // A wide photo overflows its square, and a clip does not limit the touch area.
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(match.captureTime, format: .dateTime.day().month().year()))
                            .accessibilityIdentifier("info.similarPhoto")
                        }
                    }
                }
                .scrollClipDisabled()
            }
        }
        .task(id: query) {
            // A photo asks a second time only when the index became complete in the meantime.
            guard answer?.uid != uid || query.isIndexComplete else { return }
            guard (try? await Task.sleep(for: Self.settleTime)) != nil else { return }
            let matches = await source.find(uid, source.library())
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { answer = Answer(uid: uid, matches: matches) }
        }
    }
}
