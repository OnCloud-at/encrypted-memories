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

    /// A Home Screen photo with its number of years.
    case photo(OnThisDayWidgetPhoto)
    /// The calendar symbol with the number of years of the shown photo; Lock Screen only.
    case years(Int)
    /// The calendar symbol with the text of a state without a photo.
    case message(OnThisDayWidgetContent)

    public init(content: OnThisDayWidgetContent, photoIndex: Int?, surface: Surface) {
        guard case .photos(let photos) = content, let photoIndex, photos.indices.contains(photoIndex) else {
            self = .message(content)
            return
        }
        let photo = photos[photoIndex]
        switch surface {
        case .homeScreen: self = photo.jpeg == nil ? .message(.openApp) : .photo(photo)
        case .lockScreen: self = .years(photo.yearsAgo)
        }
    }

    /// The link of a tap: a drawn Home Screen photo opens that photo by its token; the off state opens the privacy
    /// settings with the Widgets switch; everything else, the Lock Screen families included, opens the On This Day
    /// area.
    public var route: AppRoute {
        switch self {
        case .photo(let photo): photo.linkToken.map { .onThisDayPhoto(token: $0) } ?? .onThisDay
        case .message(.off): .privacySettings
        case .years, .message: .onThisDay
        }
    }
}
