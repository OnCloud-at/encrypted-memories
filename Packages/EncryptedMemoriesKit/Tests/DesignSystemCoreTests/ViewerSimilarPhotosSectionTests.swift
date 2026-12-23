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
        let answer = ViewerSimilarPhotosSection.Answer(uid: photos[2].uid, session: 1, matches: [photos[1], photos[0]])

        let library = TimelineSnapshot(orderedItems: photos)
        #expect(answer.shown(for: photos[2].uid, session: 1, in: library) == [photos[1], photos[0]])
        let withoutB = TimelineSnapshot(orderedItems: [photos[0], photos[2]])
        #expect(answer.shown(for: photos[2].uid, session: 1, in: withoutB) == [photos[0]])
        #expect(
            answer.shown(for: photos[0].uid, session: 1, in: library).isEmpty, "the answer belongs to another photo")
        for session: UInt64? in [nil, 2] {
            #expect(answer.shown(for: photos[2].uid, session: session, in: library).isEmpty, "that search has ended")
        }
    }
}
