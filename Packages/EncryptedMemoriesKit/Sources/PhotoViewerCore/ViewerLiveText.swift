import CoreGraphics
import Foundation
import PhotosCore
import VisionKit

/// On-device Live Text for the photo viewers. Only text and machine-readable codes are requested. Visual Look Up and
/// subject lifting stay off, so recognizing text never sends image content to a service.
@MainActor
public enum ViewerLiveText {
    /// Symbol of the viewer action that shows or hides the recognized text.
    public static let systemImage = "text.viewfinder"

    private static let analyzer = ImageAnalyzer()
    private static var analysisKey: UInt8 = 0

    /// The Live Text of one displayed still. Returns `nil` when the device has no Live Text support, the analysis fails,
    /// or the image contains neither text nor a code.
    ///
    /// `image` is the platform image that shows `cgImage`. It keeps its analysis as long as it lives, so a return to a
    /// photo whose image is still in memory analyzes nothing again.
    public static func analysis(of cgImage: CGImage, shownBy image: AnyObject) async -> ImageAnalysis? {
        guard ImageAnalyzer.isSupported else { return nil }
        let analysis: ImageAnalysis
        if let kept = objc_getAssociatedObject(image, &analysisKey) as? ImageAnalysis {
            analysis = kept
        } else {
            // A fresh configuration per request: the value is not Sendable, so it cannot live in shared state.
            let configuration = ImageAnalyzer.Configuration([.text, .machineReadableCode])
            guard let new = try? await analyzer.analyze(cgImage, orientation: .up, configuration: configuration) else {
                return nil
            }
            objc_setAssociatedObject(image, &analysisKey, new, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            analysis = new
        }
        return analysis.hasResults(for: [.text, .machineReadableCode]) ? analysis : nil
    }
}

/// Restarts Live Text when the photo, its displayed image, or its readiness for an analysis changes.
public struct ViewerLiveTextTaskID: Equatable {
    let uid: PhotoUID
    let image: ObjectIdentifier?
    let isReady: Bool

    public init(uid: PhotoUID, image: AnyObject?, isReady: Bool) {
        self.uid = uid
        self.image = image.map(ObjectIdentifier.init)
        self.isReady = isReady
    }
}
