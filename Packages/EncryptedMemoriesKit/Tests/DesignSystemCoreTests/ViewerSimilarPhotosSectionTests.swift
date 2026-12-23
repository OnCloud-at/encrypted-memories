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
        let answer = ViewerSimilarPhotosSection.Answer(uid: photos[2].uid, matches: [photos[1], photos[0]])

        let library = TimelineSnapshot(orderedItems: photos)
        #expect(answer.shown(for: photos[2].uid, in: library) == [photos[1], photos[0]])
        let withoutB = TimelineSnapshot(orderedItems: [photos[0], photos[2]])
        #expect(answer.shown(for: photos[2].uid, in: withoutB) == [photos[0]])
        #expect(answer.shown(for: photos[0].uid, in: library).isEmpty, "the answer belongs to another photo")
    }
}
