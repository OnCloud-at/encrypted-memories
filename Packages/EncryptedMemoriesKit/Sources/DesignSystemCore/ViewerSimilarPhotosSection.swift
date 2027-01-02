import MediaFeedCore
import PhotosCore
import SwiftUI

/// A row in the photo info that appears only when the on-device index finds a match. "See All" turns a row that is
/// longer than the info into a grid of the same matches.
public struct ViewerSimilarPhotosSection: View {
    @Environment(\.protectedContentIsCovered) private var isCovered
    private let uid: PhotoUID
    private let feed: ThumbnailFeedCore
    private let library: TimelineSnapshot
    private let search: any SimilarPhotoSearching
    private let onOpen: (PhotoItem, [PhotoItem]) -> Void

    struct Answer {
        let uid: PhotoUID
        let session: UInt64
        let matches: [PhotoUID]

        /// Only this photo's current session can show matches that are still in the library.
        func shown(for uid: PhotoUID, session: UInt64?, in library: TimelineSnapshot) -> [PhotoItem] {
            self.uid == uid && self.session == session ? matches.compactMap(library.item(for:)) : []
        }
    }

    struct Query: Equatable {
        let uid: PhotoUID
        let session: UInt64?
        let isIndexComplete: Bool

        init(_ uid: PhotoUID, session: UInt64?, complete: Bool, library: TimelineSnapshot, covered: Bool) {
            self.uid = uid
            self.session = covered || library.isEmpty ? nil : session
            isIndexComplete = complete
        }

        func needsSearch(after old: Answer?) -> Bool { isIndexComplete || old?.uid != uid || old?.session != session }
    }

    @State private var answer: Answer?
    /// The photo whose row of matches is longer than the info.
    @State private var longRowUID: PhotoUID?
    /// The person opened the matches of the shown photo as a grid.
    @State private var isGrid = false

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
        let query = Query(
            uid, session: search.visualSession, complete: search.isVisualIndexComplete, library: library,
            covered: isCovered)
        let matches = answer?.shown(for: uid, session: query.session, in: library) ?? []
        VStack(alignment: .leading, spacing: 10) {
            if !matches.isEmpty {
                let title = L10n.string("infopanel.similar_photos")
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    if longRowUID == uid, !isGrid {
                        let showAll = L10n.string("collections.see_all_albums")
                        Button(showAll) { withAnimation(.easeOut(duration: 0.2)) { isGrid = true } }
                            .buttonStyle(.borderless)
                            .font(.subheadline)
                            .headerTouchTarget()
                            .accessibilityLabel("\(showAll), \(title)")
                            .accessibilityIdentifier("info.similarPhotos.showAll")
                    }
                }
                if isGrid {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: Self.side, maximum: Self.side), spacing: 8)],
                        alignment: .leading, spacing: 8
                    ) {
                        thumbnails(matches)
                    }
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 8) { thumbnails(matches) }
                    }
                    .scrollClipDisabled()
                    // A point of rounding is no hidden photo.
                    .onScrollGeometryChange(for: Bool.self) {
                        $0.contentSize.width > $0.containerSize.width + 1
                    } action: {
                        longRowUID = $1 ? uid : nil
                    }
                }
            }
        }
        // Another photo starts as a row, also when the person returns to this one.
        .onChange(of: uid) { isGrid = false }
        .task(id: query) {
            if query.session == nil { answer = nil }
            guard let session = query.session, query.needsSearch(after: answer) else { return }
            guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
            guard let matches = try? await search.similarPhotoUIDs(to: uid, in: library), !Task.isCancelled else {
                return
            }
            withAnimation(.easeOut(duration: 0.2)) { answer = Answer(uid: uid, session: session, matches: matches) }
        }
    }

    private static let side: CGFloat = 84

    private func thumbnails(_ matches: [PhotoItem]) -> some View {
        ForEach(matches.enumerated(), id: \.element.uid) { index, match in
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
            .accessibilityValue(L10n.string("a11y.grid.position \(index + 1) \(matches.count)"))
            .accessibilityIdentifier("info.similarPhoto")
        }
    }
}
