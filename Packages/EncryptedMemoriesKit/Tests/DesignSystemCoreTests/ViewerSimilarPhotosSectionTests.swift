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
        func query(_ snapshot: TimelineSnapshot) -> ViewerSimilarPhotosSection.Query {
            .init(photos[2].uid, session: 1, complete: false, library: snapshot)
        }
        #expect(query(TimelineSnapshot()).session == nil)
        #expect(query(library).session == 1)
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
