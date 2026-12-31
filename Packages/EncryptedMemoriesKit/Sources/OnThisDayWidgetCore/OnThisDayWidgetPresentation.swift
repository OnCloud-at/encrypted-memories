import Foundation
import PhotosCore
import WidgetKit

/// What one widget family draws for one timeline entry. Only Home Screen families ever get a photo; the Lock Screen
/// families get the calendar symbol with the number of years, or the state's text.
public enum OnThisDayWidgetPresentation: Equatable, Sendable {
    public enum Surface: Equatable, Sendable {
        /// systemSmall, systemMedium, systemLarge and systemExtraLarge.
        case homeScreen
        /// The accessory families, and every family that this code does not know.
        case lockScreen

        /// Only the Home Screen families draw a photo; every other family, known or not, never does.
        public init(family: WidgetFamily) {
            switch family {
            case .systemSmall, .systemMedium, .systemLarge, .systemExtraLarge: self = .homeScreen
            #if os(iOS)
                case .accessoryCircular, .accessoryRectangular, .accessoryInline: self = .lockScreen
            #endif
            @unknown default: self = .lockScreen
            }
        }

        /// The widget reads the photo files only for a surface that draws them.
        public var drawsPhotos: Bool { self == .homeScreen }
    }

    /// A Home Screen photo of today with its number of years.
    case photo(OnThisDayWidgetPhoto)
    /// A Home Screen photo of a stored day that is not today, with its capture date, never with a number of years.
    case otherDayPhoto(OnThisDayWidgetPhoto, OnThisDayWidgetCaptureDay)
    /// The calendar symbol with the number of years of today's shown photo; Lock Screen only.
    /// The inline Lock Screen label can include the number of memories from the same year.
    case years(Int, photoCount: Int? = nil)
    /// The calendar symbol with the capture date of the shown photo of a day that is not today; Lock Screen only.
    case captureDay(OnThisDayWidgetCaptureDay)
    /// The calendar symbol with the text of a state without a photo.
    case message(OnThisDayWidgetContent)

    public init(content: OnThisDayWidgetContent, photoIndex: Int?, surface: Surface) {
        let photos: [OnThisDayWidgetPhoto]
        let isEarlier: Bool
        switch content {
        case .photos(let today):
            photos = today
            isEarlier = false
        case .otherDayPhotos(let otherDay):
            photos = otherDay
            isEarlier = true
        case .off, .locked, .preparing, .openApp, .noMemories, .noEarlierPhotos:
            self = .message(content)
            return
        }
        guard let photoIndex, photos.indices.contains(photoIndex) else {
            self = .message(content)
            return
        }
        let photo = photos[photoIndex]
        guard isEarlier else {
            switch surface {
            case .homeScreen: self = photo.jpeg == nil ? .message(.openApp) : .photo(photo)
            case .lockScreen: self = .years(photo.yearsAgo, photoCount: photo.photoCount)
            }
            return
        }
        // A photo of another day shows only with its capture date; without one it shows no photo at all.
        guard let captureDay = photo.captureDay else {
            self = .message(.openApp)
            return
        }
        switch surface {
        case .homeScreen: self = photo.jpeg == nil ? .message(.openApp) : .otherDayPhoto(photo, captureDay)
        case .lockScreen: self = .captureDay(captureDay)
        }
    }

    /// The link of a tap: a drawn Home Screen photo, of today or of another day, opens that photo by its token; the
    /// off state opens the privacy settings with the Widgets switch; everything else, the Lock Screen families
    /// included, opens the On This Day area.
    public var route: AppRoute {
        switch self {
        case .photo(let photo), .otherDayPhoto(let photo, _):
            photo.linkToken.map { .onThisDayPhoto(token: $0) } ?? .onThisDay
        case .message(.off): .privacySettings
        case .years, .captureDay, .message: .onThisDay
        }
    }
}
