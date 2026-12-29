import CoreGraphics
import PhotoViewerCore
import Testing

struct ViewerZoomGeometryTests {
    @Test func transitionImageFillsTheTileAndFitsAtTheViewer() {
        let portrait = CGSize(width: 200, height: 400)
        let square = CGSize(width: 100, height: 100)
        let wholePhoto = ViewerZoomGeometry.aspectFitSize(mediaSize: portrait, viewportSize: square)
        let viewer = ViewerZoomGeometry.aspectFitSize(
            mediaSize: portrait, viewportSize: CGSize(width: 800, height: 600))

        #expect(
            ViewerZoomGeometry.aspectFillSize(mediaSize: portrait, viewportSize: square)
                == CGSize(width: 100, height: 200))
        #expect(ViewerZoomGeometry.aspectFillSize(mediaSize: portrait, viewportSize: wholePhoto) == wholePhoto)
        #expect(ViewerZoomGeometry.aspectFillSize(mediaSize: portrait, viewportSize: viewer) == viewer)
    }
}
