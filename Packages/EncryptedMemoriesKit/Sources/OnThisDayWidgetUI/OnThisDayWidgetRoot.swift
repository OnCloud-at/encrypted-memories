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

    public init(entry: OnThisDayEntry, family: WidgetFamily) {
        self.entry = entry
        self.family = family
        scene = OnThisDayWidgetScene(entry: entry, family: family)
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

/// The entry view of the widget configurations: the root in the family that WidgetKit renders.
public struct OnThisDayWidgetEntryView: View {
    let entry: OnThisDayEntry
    @Environment(\.widgetFamily) private var family

    public init(entry: OnThisDayEntry) {
        self.entry = entry
    }

    public var body: some View {
        OnThisDayWidgetRoot(entry: entry, family: family)
    }
}

/// What one entry draws in one family. A shown photo is decoded when the scene is made, that is for each new root
/// view.
struct OnThisDayWidgetScene {
    enum Layout: Equatable {
        /// systemSmall, systemMedium, systemLarge and every family that this code does not know: the artwork.
        case card
        /// The circular Lock Screen family: the calendar symbol.
        case circular
        /// The other Lock Screen families: the calendar symbol with a text.
        case rectangular

        init(family: WidgetFamily) {
            switch family {
            #if os(iOS)
                case .accessoryCircular: self = .circular
                case .accessoryRectangular, .accessoryInline: self = .rectangular
            #endif
            default: self = .card
            }
        }
    }

    enum Kind {
        /// A Home Screen photo over the artwork, with its number of years.
        case photo(CGImage, yearsAgo: Int)
        /// The gallery's sample: the artwork with a number of years.
        case sample(yearsAgo: Int)
        /// Preparing or locked: the title, never redacted.
        case title
        /// A state's text.
        case message(String)
        /// The number of years of the shown photo; on the Lock Screen, which never draws a photo.
        case years(Int)
    }

    let layout: Layout
    let kind: Kind

    init(entry: OnThisDayEntry, family: WidgetFamily) {
        layout = Layout(family: family)
        switch entry.presentation(in: family) {
        case .message(.openApp) where entry.isGallerySample:
            kind = .sample(yearsAgo: 1)
        case .photo(let photo):
            // A photo that does not decode shows the artwork with the hint to open the app.
            kind =
                photo.image.map { .photo($0, yearsAgo: photo.yearsAgo) }
                ?? .message(OnThisDayWidgetText.message(for: .openApp))
        case .years(let years):
            kind = .years(years)
        case .message(.locked), .message(.preparing):
            kind = .title
        case .message(let content):
            kind = .message(OnThisDayWidgetText.message(for: content))
        }
    }
}

/// The widget's texts: its hints and the existing On This Day texts.
enum OnThisDayWidgetText {
    static func message(for content: OnThisDayWidgetContent) -> String {
        switch content {
        case .off: L10n.string("widget.off")
        case .openApp, .photos, .locked, .preparing: L10n.string("widget.onthisday.open_app")
        case .noMemories: OnThisDayCopy.noMemories
        }
    }
}
