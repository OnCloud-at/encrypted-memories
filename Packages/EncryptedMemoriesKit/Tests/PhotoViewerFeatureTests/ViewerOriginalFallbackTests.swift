import Foundation
import PhotosCore
import Testing

@testable import PhotoViewerCore

@Suite struct ViewerOriginalFallbackTests {
    @Test func aPhotoThatTheLibraryNoLongerHoldsIsNotStreamed() {
        #expect(!ViewerOriginalFallback.streamsAfterFailedPreview(PhotoNodeNotFoundError()))
    }

    @Test func everyOtherFailureOfThePreviewStillTriesTheStream() {
        #expect(ViewerOriginalFallback.streamsAfterFailedPreview(CocoaError(.fileReadUnknown)))
        #expect(ViewerOriginalFallback.streamsAfterFailedPreview(CancellationError()))
        #expect(ViewerOriginalFallback.streamsAfterFailedPreview(URLError(.notConnectedToInternet)))
    }
}
