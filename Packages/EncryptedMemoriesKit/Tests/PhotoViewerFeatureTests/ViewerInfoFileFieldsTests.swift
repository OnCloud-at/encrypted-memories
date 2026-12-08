import PhotoViewerCore
import PhotosCore
import Testing

@Suite struct ViewerInfoFileFieldsTests {
    @Test(arguments: [1e300, Double.infinity, Double.nan])
    func invalidDurationDoesNotCreateARow(seconds: Double) {
        #expect(
            ViewerInfoFileFields(metadata: PhotoMetadata(durationSeconds: seconds), fallbackDuration: nil).duration
                == nil)
    }

    @Test func durationBoundsAndInvalidMetadataFallback() {
        #expect(PhotoDuration.roundedSeconds(nil) == nil)
        #expect(PhotoDuration.roundedSeconds(0) == nil)
        #expect(PhotoDuration.roundedSeconds(-0.0) == nil)
        #expect(PhotoDuration.roundedSeconds(Double(Int.max)) == nil)
        #expect(PhotoDuration.roundedSeconds(Double(Int.max).nextDown) == 9_223_372_036_854_774_784)
        #expect(PhotoDuration.roundedSeconds(-.infinity) == nil)
        #expect(PhotoDuration.roundedSeconds(-1) == nil)
        #expect(
            ViewerInfoFileFields(metadata: PhotoMetadata(durationSeconds: .nan), fallbackDuration: 9).duration
                == "0:09")
    }
}
