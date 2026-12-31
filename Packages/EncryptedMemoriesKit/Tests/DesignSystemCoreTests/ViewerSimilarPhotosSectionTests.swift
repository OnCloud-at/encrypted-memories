import Foundation
import PhotosCore
import Testing

@testable import DesignSystemCore

@MainActor @Suite struct ViewerSimilarPhotosSectionTests {
    @Test func aPhotoThatLeftTheLibraryLeavesTheRow() {
        let photos = ["a", "b", "open"].map {
            PhotoItem(
                uid: PhotoUID(volumeID: "own", nodeID: $0), captureTime: Date(timeIntervalSince1970: 1),
                mediaType: "image/jpeg")
        }
        let answer = ViewerSimilarPhotosSection.Answer(
            uid: photos[2].uid, session: 1, matches: [photos[1].uid, photos[0].uid])

        let library = TimelineSnapshot(orderedItems: photos)
        #expect(answer.shown(for: photos[2].uid, session: 1, in: library) == [photos[1], photos[0]])
        func query(
            _ snapshot: TimelineSnapshot, covered: Bool = false, complete: Bool = false
        ) -> ViewerSimilarPhotosSection.Query {
            .init(photos[2].uid, session: 1, complete: complete, library: snapshot, covered: covered)
        }
        #expect(query(TimelineSnapshot()).session == nil)
        let locked = query(library, covered: true)
        #expect(locked != query(library), "covering the viewer cancels the dwell or scan")
        #expect(locked.session == nil)
        #expect(answer.shown(for: photos[2].uid, session: locked.session, in: library).isEmpty)
        #expect(query(library).session == 1, "unlocking starts a fresh query")
        #expect(!query(library).needsSearch(after: answer), "new indexing work keeps the previous answer")
        #expect(query(library, complete: true).needsSearch(after: answer), "completion refreshes the answer")
        #expect(query(library).needsSearch(after: nil), "unlock has no earlier answer to reuse")
        let withoutB = TimelineSnapshot(orderedItems: [photos[0], photos[2]])
        #expect(query(library) == query(withoutB), "normal library edits do not restart the scan")
        #expect(answer.shown(for: photos[2].uid, session: 1, in: withoutB) == [photos[0]])
        #expect(
            answer.shown(for: photos[0].uid, session: 1, in: library).isEmpty, "the answer belongs to another photo")
        for session: UInt64? in [nil, 2] {
            #expect(answer.shown(for: photos[2].uid, session: session, in: library).isEmpty, "that search has ended")
        }
    }
}
