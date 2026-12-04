import OnThisDayWidgetCore
import PhotosCore
import SwiftUI
import WidgetKit

/// The widgets of the iOS app and of the macOS app: the same sources, the same rules. The Lock Screen families exist
/// only on iOS.
@main
struct EncryptedMemoriesWidgets: WidgetBundle {
    var body: some Widget {
        OnThisDayWidget()
        #if os(iOS)
            OnThisDayLockScreenWidget()
        #endif
    }
}

/// Today's On This Day photos in a Home Screen or desktop widget, one at a time, as the background. The widget reads
/// only the sealed folder that the app writes while the switch in its privacy settings is on.
struct OnThisDayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: OnThisDayWidgetLocation.widgetKind, provider: OnThisDayTimelineProvider()) { entry in
            OnThisDayWidgetView(entry: entry)
        }
        .configurationDisplayName(OnThisDayCopy.title)
        .description(L10n.string("widget.onthisday.description"))
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        // The photo is the content; the system must not replace it with a plain background. This makes the widget
        // ineligible where a removable background is required, so the Lock Screen families have their own widget.
        .containerBackgroundRemovable(false)
        #if os(iOS)
            // iOS can show this widget on a Mac of the same Apple Account. This only lowers the offer in that gallery;
            // it blocks nothing. The API does not exist on macOS, so the macOS widget compiles without it.
            .disfavoredLocations([.iPhoneWidgetsOnMac], for: [.systemSmall, .systemMedium, .systemLarge])
        #endif
    }
}

#if os(iOS)
    /// The Lock Screen widget: never a photo, only the calendar symbol and the number of years, or the state's text.
    struct OnThisDayLockScreenWidget: Widget {
        var body: some WidgetConfiguration {
            StaticConfiguration(
                kind: OnThisDayWidgetLocation.lockScreenWidgetKind, provider: OnThisDayTimelineProvider()
            ) { entry in
                OnThisDayWidgetView(entry: entry)
            }
            .configurationDisplayName(OnThisDayCopy.title)
            .description(L10n.string("widget.onthisday.description"))
            .supportedFamilies([.accessoryRectangular, .accessoryCircular])
        }
    }
#endif

struct OnThisDayEntry: TimelineEntry {
    let date: Date
    let content: OnThisDayWidgetContent
    let photoIndex: Int?
    /// The widget gallery: sample content, never a stored photo.
    var isGallerySample = false

    func presentation(in family: WidgetFamily) -> OnThisDayWidgetPresentation {
        OnThisDayWidgetPresentation(content: content, photoIndex: photoIndex, surface: .init(family: family))
    }

    /// One year ago, without a photo: what the gallery shows.
    static let gallerySample = OnThisDayEntry(
        date: .now, content: .photos([OnThisDayWidgetPhoto(yearsAgo: 1, jpeg: nil)]), photoIndex: 0,
        isGallerySample: true)
}

/// Reads the sealed folder for each timeline through `OnThisDayWidgetTimeline`; the gallery and the placeholder never
/// read it. A Lock Screen family reads only the manifest, never a photo file.
struct OnThisDayTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> OnThisDayEntry {
        OnThisDayEntry(date: .now, content: .preparing, photoIndex: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (OnThisDayEntry) -> Void) {
        guard !context.isPreview else {
            completion(.gallerySample)
            return
        }
        completion(timeline(now: .now, family: context.family).entries.first ?? placeholder(in: context))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<OnThisDayEntry>) -> Void) {
        completion(timeline(now: .now, family: context.family))
    }

    private func timeline(now: Date, family: WidgetFamily) -> Timeline<OnThisDayEntry> {
        let composed = OnThisDayWidgetTimeline.timeline(
            folder: OnThisDayWidgetFolder(), surface: .init(family: family), now: now)
        let entries = composed.entries.map {
            OnThisDayEntry(date: $0.date, content: $0.content, photoIndex: $0.photoIndex)
        }
        return Timeline(entries: entries, policy: composed.nextReload.map { .after($0) } ?? .never)
    }
}

struct OnThisDayWidgetView: View {
    let entry: OnThisDayEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch entry.presentation(in: family) {
            case .message(.openApp) where entry.isGallerySample:
                OnThisDayCardView(yearsAgo: 1) {
                    LinearGradient(colors: [.orange, .pink], startPoint: .topLeading, endPoint: .bottomTrailing)
                }
            case .photo(let photo):
                if let image = photo.image {
                    OnThisDayCardView(yearsAgo: photo.yearsAgo) {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .privacySensitive()
                            .accessibilityHidden(true)
                    }
                } else {
                    OnThisDayMessageView(text: OnThisDayWidgetText.message(for: .openApp), family: family)
                }
            case .years(let years):
                OnThisDayYearsView(years: years, family: family)
            case .message(.locked), .message(.preparing):
                OnThisDayMessageView(
                    text: OnThisDayWidgetText.message(for: .openApp), family: family,
                    accessibilityText: OnThisDayCopy.title
                )
                .redacted(reason: .placeholder)
            case .message(let content):
                OnThisDayMessageView(text: OnThisDayWidgetText.message(for: content), family: family)
            }
        }
        .widgetURL(AppRouteURL.url(for: entry.presentation(in: family).route))
    }
}

/// A photo, or the gallery's sample, as the non-removable background with its number of years. The photo is marked
/// privacy sensitive, so the system redacts it where it applies the privacy redaction, for example on a locked iPhone
/// without access when locked.
struct OnThisDayCardView<Fill: View>: View {
    let yearsAgo: Int
    @ViewBuilder let fill: Fill

    /// A dark gradient under the text, from this opacity at the bottom edge to clear, so the white text stays legible
    /// on a bright photo. The photo above it is unchanged.
    static var scrimOpacity: Double { 0.45 }
    static var scrimHeight: CGFloat { 64 }

    var body: some View {
        Text(OnThisDayCopy.yearsAgo(yearsAgo))
            .font(.headline)
            .foregroundStyle(.white)
            .shadow(radius: 3)
            .lineLimit(2)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .containerBackground(for: .widget) {
                fill.overlay(alignment: .bottom) {
                    LinearGradient(
                        colors: [.black.opacity(Self.scrimOpacity), .clear], startPoint: .bottom, endPoint: .top
                    )
                    .frame(height: Self.scrimHeight)
                }
            }
    }
}

/// The Lock Screen with a shown photo: the calendar symbol and the number of years, never the photo.
struct OnThisDayYearsView: View {
    let years: Int
    let family: WidgetFamily

    var body: some View {
        Group {
            if family.isAccessoryCircular {
                VStack(spacing: 0) {
                    Image(systemName: "calendar").font(.title3)
                    Text(years, format: .number).font(.caption)
                }
            } else {
                Label(OnThisDayCopy.yearsAgo(years), systemImage: "calendar").font(.caption)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(OnThisDayCopy.yearsAgo(years))
        .containerBackground(for: .widget) { OnThisDayWidgetBackground(family: family) }
    }
}

/// A state without a photo: the calendar symbol and, where it fits, its text.
struct OnThisDayMessageView: View {
    let text: String
    let family: WidgetFamily
    /// What VoiceOver reads; the text itself unless the view is a placeholder.
    var accessibilityText: String?

    var body: some View {
        Group {
            switch family {
            #if os(iOS)
                case .accessoryCircular:
                    Image(systemName: "calendar").font(.title2)
                case .accessoryRectangular:
                    Label(text, systemImage: "calendar").font(.caption).lineLimit(3)
            #endif
            default:
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "calendar").font(.title2).foregroundStyle(.secondary)
                    Text(text).font(.footnote).foregroundStyle(.secondary).minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText ?? text)
        .containerBackground(for: .widget) { OnThisDayWidgetBackground(family: family) }
    }
}

struct OnThisDayWidgetBackground: View {
    let family: WidgetFamily

    var body: some View {
        if family.isAccessoryCircular {
            #if os(iOS)
                AccessoryWidgetBackground()
            #endif
        } else {
            Color.clear
        }
    }
}

extension WidgetFamily {
    /// The circular Lock Screen family, which exists only on iOS.
    var isAccessoryCircular: Bool {
        #if os(iOS)
            self == .accessoryCircular
        #else
            false
        #endif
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
