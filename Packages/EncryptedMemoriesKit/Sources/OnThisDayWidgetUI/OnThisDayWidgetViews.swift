import PhotosCore
import SwiftUI
import WidgetKit

/// The container background of a scene. On the Home Screen and the desktop it is the artwork, with the photo over it;
/// the photo is privacy sensitive, so where the system redacts it the artwork shows. The Lock Screen keeps the
/// system's accessory background.
struct OnThisDayWidgetBackdrop: View {
    let scene: OnThisDayWidgetScene

    /// A dark gradient under the photo's label, from this opacity at the bottom edge to clear, so that the white
    /// text stays legible on a bright photo.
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
                    LinearGradient(
                        colors: [.black.opacity(Self.scrimOpacity), .clear], startPoint: .bottom, endPoint: .top
                    )
                    .frame(height: Self.scrimHeight)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
        case .circular:
            AccessoryWidgetBackground()
        case .rectangular:
            Color.clear
        }
    }
}

/// The content over the backdrop: white text on the artwork or the photo, and the artwork's calendar mark beside the
/// text, which gives way to the text; on the Lock Screen the calendar symbol, which is never redacted, with the number
/// of years or the state's text.
struct OnThisDayWidgetSceneContent: View {
    let scene: OnThisDayWidgetScene

    var body: some View {
        switch scene.layout {
        case .card: card
        case .circular: circular
        case .rectangular: rectangular
        }
    }

    @ViewBuilder private var card: some View {
        switch scene.kind {
        case .photo(_, let label):
            Self.cardText(label, font: .headline, lineLimit: 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        case .sample(let years):
            GeometryReader { proxy in
                HStack(alignment: .bottom, spacing: 8) {
                    Self.cardText(OnThisDayCopy.yearsAgo(years), font: .headline, lineLimit: 2).layoutPriority(2)
                    Spacer(minLength: 0)
                    OnThisDayWidgetMark(maxSide: Self.markSide(in: proxy.size)).layoutPriority(1)
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottom)
            }
        case .photoLabel(_, let long):
            Self.textOverMark(long, font: .headline)
        case .title:
            Self.textOverMark(OnThisDayCopy.title, font: .headline).unredacted()
        case .message(let text):
            Self.textOverMark(text, font: Self.messageFont)
        }
    }

    /// A state's text at the top and the calendar mark at the bottom edge, never over each other: the text takes the
    /// room it needs first, and the mark shrinks into what is left, down to nothing.
    private static func textOverMark(_ text: String, font: Font) -> some View {
        GeometryReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                cardText(text, font: font, lineLimit: nil)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(2)
                Spacer(minLength: 0)
                OnThisDayWidgetMark(maxSide: markSide(in: proxy.size))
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
            .minimumScaleFactor(0.8)
            .anchorPreference(key: OnThisDayWidgetPartFrames.self, value: .bounds) { [.text: $0] }
    }

    @ViewBuilder private var circular: some View {
        switch scene.kind {
        case .photoLabel(let short, let long):
            Self.symbolOverText(short, accessibilityLabel: long)
        case .sample(let years):
            Self.symbolOverText(years.formatted(), accessibilityLabel: OnThisDayCopy.yearsAgo(years))
        case .photo(_, let label):
            Self.symbol.font(.title2).accessibilityLabel(label)
        case .title:
            Self.symbol.font(.title2).accessibilityLabel(OnThisDayCopy.title)
        case .message(let text):
            Self.symbol.font(.title2).accessibilityLabel(text)
        }
    }

    @ViewBuilder private var rectangular: some View {
        switch scene.kind {
        case .photoLabel(_, let long), .photo(_, let long):
            Self.label(long)
        case .sample(let years):
            Self.label(OnThisDayCopy.yearsAgo(years))
        case .title:
            Self.label(OnThisDayCopy.title).unredacted()
        case .message(let text):
            Self.label(text)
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

    private static func label(_ text: String) -> some View {
        Label {
            Text(text).lineLimit(3)
                .anchorPreference(key: OnThisDayWidgetPartFrames.self, value: .bounds) { [.text: $0] }
        } icon: {
            symbol
        }
        .font(Self.accessoryFont)
        .dynamicTypeSize(...accessoryTextSizeLimit)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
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
