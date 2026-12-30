import PhotosCore
import SwiftUI
import WidgetKit

/// The container background of a scene. On the Home Screen and the desktop it is the artwork, with the photo over it;
/// the photo is privacy sensitive, so where the system redacts it the artwork shows. The Lock Screen keeps the
/// system's accessory background.
struct OnThisDayWidgetBackdrop: View {
    let scene: OnThisDayWidgetScene

    /// A dark gradient under the photo's label, from this opacity at the bottom edge to clear, so that the white
    /// text stays legible on a bright photo. Its height is `scrimHeight` at the default text size and grows with the
    /// label up to the card's text size limit, so that a label of two larger lines lies on it.
    static let scrimOpacity: Double = 0.45
    static let scrimHeight: CGFloat = 64

    var body: some View {
        switch scene.layout {
        case .card:
            ZStack {
                OnThisDayWidgetArtwork()
                if case .photo(let image, _) = scene.kind {
                    Color.clear
                        .overlay {
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .scaledToFill()
                                .privacySensitive()
                                .accessibilityHidden(true)
                        }
                        .clipped()
                }
                if scene.kind.showsYearsOnCard {
                    OnThisDayWidgetScrim().frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
            .dynamicTypeSize(...scene.cardTextSizeLimit)
        case .circular:
            AccessoryWidgetBackground()
        case .rectangular, .inline:
            Color.clear
        }
    }
}

/// The dark gradient at the bottom edge of a photo card, as high as the label needs: `scrimHeight` at the default
/// text size, scaled like the label's font.
struct OnThisDayWidgetScrim: View {
    @ScaledMetric(relativeTo: .headline) private var height = OnThisDayWidgetBackdrop.scrimHeight

    var body: some View {
        LinearGradient(
            colors: [.black.opacity(OnThisDayWidgetBackdrop.scrimOpacity), .clear], startPoint: .bottom,
            endPoint: .top
        )
        .frame(height: height)
        .anchorPreference(key: OnThisDayWidgetPartFrames.self, value: .bounds) { [.scrim: $0] }
    }
}

/// The content over the backdrop: white text on the artwork or the photo, and the artwork's calendar mark beside the
/// text, which gives way to the text; on the Lock Screen the calendar symbol, which is never redacted, with the number
/// of years or the state's text.
struct OnThisDayWidgetSceneContent: View {
    @Environment(\.redactionReasons) private var redactionReasons
    let scene: OnThisDayWidgetScene

    var body: some View {
        switch scene.layout {
        case .card: card.dynamicTypeSize(...scene.cardTextSizeLimit)
        case .circular: circular
        case .rectangular, .inline: accessoryText
        }
    }

    @ViewBuilder private var card: some View {
        switch scene.kind {
        case .photo(_, let label):
            Self.cardText(label, font: Self.labelFont, lineLimit: 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        case .sample(_, let label):
            GeometryReader { proxy in
                HStack(alignment: .bottom, spacing: Self.markSpacing) {
                    Self.cardText(label, font: Self.labelFont, lineLimit: 2).layoutPriority(2)
                    Spacer(minLength: 0)
                    OnThisDayWidgetMark(
                        maxSide: Self.markSide(in: proxy.size), shownFrom: OnThisDayWidgetMark.sampleMinimumSide
                    )
                    .layoutPriority(1)
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottom)
            }
        case .photoLabel(_, let long):
            Self.textOverMark(long, font: Self.labelFont)
        case .title(let text):
            Self.textOverMark(text, font: Self.labelFont).unredacted()
        case .message(let text):
            Self.textOverMark(text, font: Self.messageFont)
        }
    }

    /// The gap in points between a text and the calendar mark beside or under it.
    static let markSpacing: CGFloat = 8

    /// The font of a photo's label and of the title.
    static let labelFont = Font.headline

    /// The largest text size of the Home Screen card of `family`: above it, the text stays at this size. Apple lists
    /// the small widget at 141 points on the smallest iPhone screen and on the iPad. There the text column is 109
    /// points wide inside the margins, and the German hint to turn widgets on still fits at xxLarge after it
    /// shrinks to `cardTextMinimumScale`, and no longer at xxxLarge, where the system cuts it. The medium and the
    /// large widget have room for xxxLarge, the size of the Lock Screen widgets. Text up to the limit is as large as
    /// the person set it, and VoiceOver reads the full text at every size.
    static func cardTextSizeLimit(for family: WidgetFamily) -> DynamicTypeSize {
        family == .systemSmall ? .xxLarge : .xxxLarge
    }

    /// A state's text at the top and the calendar mark at the bottom edge, never over each other: the text takes the
    /// room it needs first, and the mark shrinks into what is left, down to nothing.
    private static func textOverMark(_ text: String, font: Font) -> some View {
        GeometryReader { proxy in
            VStack(alignment: .leading, spacing: markSpacing) {
                cardText(text, font: font, lineLimit: nil)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(2)
                Spacer(minLength: 0)
                OnThisDayWidgetMark(maxSide: markSide(in: proxy.size), shownFrom: OnThisDayWidgetMark.minimumSide)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .layoutPriority(1)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
    }

    private static func markSide(in size: CGSize) -> CGFloat {
        min(size.width, size.height) * OnThisDayWidgetMark.share
    }

    private static func cardText(_ text: String, font: Font, lineLimit: Int?) -> some View {
        Text(text)
            .font(font)
            .foregroundStyle(.white)
            .shadow(radius: 3)
            .lineLimit(lineLimit)
            .minimumScaleFactor(cardTextMinimumScale)
            .anchorPreference(key: OnThisDayWidgetPartFrames.self, value: .bounds) { [.text: $0] }
    }

    /// The text of the card shrinks to this share of its size before it is cut.
    static let cardTextMinimumScale: CGFloat = 0.8

    @ViewBuilder private var circular: some View {
        switch scene.kind {
        case .photoLabel(let short, let long):
            Self.symbolOverText(short, accessibilityLabel: long)
        case .sample(let years, let label):
            Self.symbolOverText(years.formatted(), accessibilityLabel: label)
        case .photo(_, let label):
            Self.symbol.font(.title2).accessibilityLabel(label)
        case .title(let text):
            Self.symbol.font(.title2).accessibilityLabel(text)
        case .message(let text):
            Self.symbol.font(.title2).accessibilityLabel(text)
        }
    }

    @ViewBuilder private var accessoryText: some View {
        let inline = scene.layout == .inline
        let lineLimit = inline ? 1 : 3
        switch scene.kind {
        case .photoLabel(_, let text):
            label(text, lineLimit: lineLimit, isSensitive: inline)
        case .photo(_, let text), .sample(_, let text), .message(let text):
            label(text, lineLimit: lineLimit)
        case .title(let text):
            label(text, lineLimit: lineLimit).unredacted()
        }
    }

    /// The round widget is small: its text grows with Dynamic Type only up to `accessoryTextSizeLimit`, and a long year,
    /// such as an era name, shrinks to one line. VoiceOver reads the full label.
    private static func symbolOverText(_ text: String, accessibilityLabel: String) -> some View {
        VStack(spacing: 0) {
            symbol.font(.title3)
            Text(text).font(.caption).lineLimit(1).minimumScaleFactor(0.5)
                .anchorPreference(key: OnThisDayWidgetPartFrames.self, value: .bounds) { [.text: $0] }
        }
        .dynamicTypeSize(...accessoryTextSizeLimit)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    /// The font of a state's text on the artwork, and of the text of the rectangular Lock Screen widget.
    static let messageFont = Font.footnote
    static let accessoryFont = Font.caption

    /// The largest text size of the Lock Screen widgets: above it, the year no longer fits the circle and a date no
    /// longer fits one line of the rectangle.
    static let accessoryTextSizeLimit = DynamicTypeSize.xxxLarge

    private func label(_ text: String, lineLimit: Int, isSensitive: Bool = false) -> some View {
        Label {
            Text(text).lineLimit(lineLimit)
                .privacySensitive(isSensitive)
                .anchorPreference(key: OnThisDayWidgetPartFrames.self, value: .bounds) { [.text: $0] }
        } icon: {
            Self.symbol
        }
        .font(Self.accessoryFont)
        .dynamicTypeSize(...Self.accessoryTextSizeLimit)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isSensitive && redactionReasons.contains(.privacy) ? OnThisDayCopy.title : text)
    }

    /// The calendar symbol of the On This Day area; the system never redacts it into a bar.
    private static var symbol: some View {
        Image(systemName: "calendar")
            .unredacted()
            .anchorPreference(key: OnThisDayWidgetPartFrames.self, value: .bounds) { [.symbol: $0] }
    }
}

extension OnThisDayWidgetScene.Kind {
    /// The photo's label at the bottom of a card, over the scrim.
    var showsYearsOnCard: Bool {
        switch self {
        case .photo, .sample: true
        case .title, .message, .photoLabel: false
        }
    }
}
