import Foundation
import OnThisDayWidgetCore
import WidgetKit

/// One timeline entry of the On This Day widgets: what the folder holds at `date` and which of its photos it shows.
public struct OnThisDayEntry: TimelineEntry, Sendable {
    public let date: Date
    public let content: OnThisDayWidgetContent
    public let photoIndex: Int?
    /// The widget gallery: sample content, never a stored photo.
    public let isGallerySample: Bool

    public init(date: Date, content: OnThisDayWidgetContent, photoIndex: Int?, isGallerySample: Bool = false) {
        self.date = date
        self.content = content
        self.photoIndex = photoIndex
        self.isGallerySample = isGallerySample
    }

    func presentation(in family: WidgetFamily) -> OnThisDayWidgetPresentation {
        OnThisDayWidgetPresentation(content: content, photoIndex: photoIndex, surface: .init(family: family))
    }

    /// One year ago, without a photo: what the gallery shows.
    public static let gallerySample = OnThisDayEntry(
        date: .now, content: .photos([OnThisDayWidgetPhoto(yearsAgo: 1, jpeg: nil)]), photoIndex: 0,
        isGallerySample: true)
}
