import MediaFeedCore
import PhotosCore
import SwiftUI

/// The photos that look like the open one, as a row in the viewer's Info on every platform. It shows nothing until there
/// is a match, so a photo without similar photos and Smart Search that is off look the same.
public struct ViewerSimilarPhotosSection: View {
    private static let side: CGFloat = 84
    /// Paging with the Info open starts a query only for a photo that stays on screen this long.
    private static let settleTime = Duration.milliseconds(400)

    private let uid: PhotoUID
    private let feed: ThumbnailFeedCore
    private let library: TimelineSnapshot
    private let search: any SimilarPhotoSearching
    private let onOpen: (PhotoItem, [PhotoItem]) -> Void

    struct Answer {
        let uid: PhotoUID
        let session: UInt64
        let matches: [PhotoItem]

        /// The matches of `uid` that `library` still holds; a photo that left it, also on another device, is gone. Another
        /// session, or none, never shows the answer of an earlier one.
        func shown(for uid: PhotoUID, session: UInt64?, in library: TimelineSnapshot) -> [PhotoItem] {
            self.uid == uid && self.session == session ? matches.compactMap { library.item(for: $0.uid) } : []
        }
    }

    struct Query: Equatable {
        let uid: PhotoUID
        let session: UInt64?
        let isIndexComplete: Bool

        init(_ uid: PhotoUID, session: UInt64?, complete: Bool, library: TimelineSnapshot) {
            self.uid = uid
            self.session = library.isEmpty ? nil : session
            isIndexComplete = complete
        }
    }

    @State private var answer: Answer?

    /// `onOpen` gets the match that the person chose and all shown matches in their order.
    public init(
        uid: PhotoUID, feed: ThumbnailFeedCore, library: TimelineSnapshot, search: any SimilarPhotoSearching,
        onOpen: @escaping (PhotoItem, [PhotoItem]) -> Void
    ) {
        self.uid = uid
        self.feed = feed
        self.library = library
        self.search = search
        self.onOpen = onOpen
    }

    public var body: some View {
        let query = Query(uid, session: search.visualSession, complete: search.isVisualIndexComplete, library: library)
        let matches = answer?.shown(for: uid, session: query.session, in: library) ?? []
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
            guard let session = query.session,
                answer?.uid != uid || answer?.session != session || query.isIndexComplete
            else { return }
            guard (try? await Task.sleep(for: Self.settleTime)) != nil else { return }
            let matches = await search.similarPhotos(to: uid, in: library)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { answer = Answer(uid: uid, session: session, matches: matches) }
        }
    }
}
