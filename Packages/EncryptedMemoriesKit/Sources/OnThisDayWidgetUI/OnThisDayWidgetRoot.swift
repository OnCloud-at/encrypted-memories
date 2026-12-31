import OnThisDayWidgetCore
import PhotosCore
import SwiftUI
import WidgetKit

/// The view of one entry in one family, for every On This Day widget on iOS and macOS. It draws its backdrop as the
/// widget's container background and links a tap to the entry's route.
public struct OnThisDayWidgetRoot: View {
    let entry: OnThisDayEntry
    let family: WidgetFamily
    let scene: OnThisDayWidgetScene

    /// `locale` formats the capture date of a photo of another day.
    public init(entry: OnThisDayEntry, family: WidgetFamily, locale: Locale = .current) {
        self.entry = entry
        self.family = family
        scene = OnThisDayWidgetScene(entry: entry, family: family, locale: locale)
    }

    public var body: some View {
        OnThisDayWidgetSceneContent(scene: scene)
            .containerBackground(for: .widget) { OnThisDayWidgetBackdrop(scene: scene) }
            .widgetURL(AppRouteURL.url(for: entry.presentation(in: family).route))
    }

    /// The same backdrop and content without WidgetKit's container, which `ImageRenderer` does not draw: the backdrop
    /// under the content, with the content inset by `testContentMargin` as WidgetKit insets it.
    var composedForTesting: some View {
        ZStack {
            OnThisDayWidgetBackdrop(scene: scene)
            OnThisDayWidgetSceneContent(scene: scene).padding(Self.testContentMargin)
        }
    }

    /// The content margin of a Home Screen widget, about what WidgetKit applies.
    static let testContentMargin: CGFloat = 16
}

/// The entry view of the widget configurations: the root in the family and locale that WidgetKit renders.
public struct OnThisDayWidgetEntryView: View {
    let entry: OnThisDayEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.locale) private var locale

    public init(entry: OnThisDayEntry) {
        self.entry = entry
    }

    public var body: some View {
        OnThisDayWidgetRoot(entry: entry, family: family, locale: locale)
    }
}

/// What one entry draws in one family. A shown photo uses the bitmap that its timeline decoded once. A photo without such
/// a bitmap, because no timeline built it (a test or a preview) or because the timeline's decode failed, is decoded when
/// the scene is made.
struct OnThisDayWidgetScene {
    enum Layout: Equatable {
        /// systemSmall, systemMedium, systemLarge and every family that this code does not know: the artwork.
        case card
        /// The circular Lock Screen family: the calendar symbol.
        case circular
        /// The rectangular Lock Screen family: the calendar symbol beside text.
        case rectangular
        /// The line above the clock on the Lock Screen.
        case inline

        init(family: WidgetFamily) {
            switch family {
            #if os(iOS)
                case .accessoryCircular: self = .circular
                case .accessoryRectangular: self = .rectangular
                case .accessoryInline: self = .inline
            #endif
            default: self = .card
            }
        }
    }

    enum Kind {
        /// A Home Screen photo over the artwork, with its label: today's number of years, or another day's capture
        /// date.
        case photo(CGImage, label: String)
        /// The gallery's sample: the artwork with a number of years and its text.
        case sample(yearsAgo: Int, label: String)
        /// Preparing or locked: the title, never redacted.
        case title(String)
        /// A state's text.
        case message(String)
        /// The shown photo on the Lock Screen, which never draws a photo: a short label for the circular family (the
        /// number of years, or the capture year) and a long one (the number of years, or the capture date).
        case photoLabel(short: String, long: String)
    }

    let layout: Layout
    let kind: Kind
    /// The largest text size of the card of this family (`OnThisDayWidgetSceneContent.cardTextSizeLimit(for:)`).
    let cardTextSizeLimit: DynamicTypeSize

    /// A scene with a given text, for the tests that render a state in each language.
    init(family: WidgetFamily, kind: Kind) {
        layout = Layout(family: family)
        cardTextSizeLimit = OnThisDayWidgetSceneContent.cardTextSizeLimit(for: family)
        self.kind = kind
    }

    init(entry: OnThisDayEntry, family: WidgetFamily, locale: Locale = .current) {
        layout = Layout(family: family)
        cardTextSizeLimit = OnThisDayWidgetSceneContent.cardTextSizeLimit(for: family)
        // A photo that does not decode shows the artwork with the hint to open the app.
        let openApp = Kind.message(OnThisDayWidgetText.message(for: .openApp))
        switch entry.presentation(in: family) {
        case .message(.openApp) where entry.isGallerySample:
            kind = .sample(yearsAgo: 1, label: OnThisDayCopy.yearsAgo(1))
        case .photo(let photo):
            kind =
                (photo.decoded ?? photo.image).map { .photo($0, label: OnThisDayCopy.yearsAgo(photo.yearsAgo)) }
                ?? openApp
        case .otherDayPhoto(let photo, let captureDay):
            kind = (photo.decoded ?? photo.image).map { .photo($0, label: captureDay.label(locale: locale)) } ?? openApp
        case .years(let years, let photos):
            let age = OnThisDayCopy.yearsAgo(years)
            let label =
                if layout == .inline, let photos, photos > 0 { "\(age) · \(L10n.photoCount(photos))" } else { age }
            kind = .photoLabel(short: years.formatted(.number.locale(locale)), long: label)
        case .captureDay(let captureDay):
            kind = .photoLabel(short: captureDay.yearLabel(locale: locale), long: captureDay.label(locale: locale))
        case .message(.locked), .message(.preparing):
            kind = .title(OnThisDayCopy.title)
        case .message(let content):
            kind = .message(OnThisDayWidgetText.message(for: content))
        }
    }
}

/// The widget's texts: its hints and the existing On This Day texts.
enum OnThisDayWidgetText {
    /// The widget's own short text for a library without a photo from an earlier year: the On This Day area's sentence
    /// does not fit the Lock Screen widget.
    static let noEarlierPhotosKey = "widget.onthisday.no_earlier_photos"

    static func message(for content: OnThisDayWidgetContent) -> String {
        switch content {
        case .off: L10n.string("widget.off")
        case .openApp, .photos, .otherDayPhotos, .locked, .preparing: L10n.string("widget.onthisday.open_app")
        case .noMemories: OnThisDayCopy.noMemories
        case .noEarlierPhotos: L10n.string(String.LocalizationValue(noEarlierPhotosKey))
        }
    }
}
