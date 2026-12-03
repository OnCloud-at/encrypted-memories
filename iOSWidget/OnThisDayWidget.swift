import PhotosCore
import SwiftUI
import WidgetKit

@main
struct EncryptedMemoriesWidgets: WidgetBundle {
    var body: some Widget {
        OnThisDayWidget()
    }
}

/// Today's On This Day photos. Until the widget is turned on in the app's privacy settings it shows
/// only the hint where to turn it on, and it stores and reads no library data.
struct OnThisDayWidget: Widget {
    static let kind = "at.oncloud.encryptedmemories.onthisday"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: OnThisDayTimelineProvider()) { _ in
            OnThisDayOffView()
        }
        .configurationDisplayName(L10n.string("onthisday.title"))
        .description(L10n.string("widget.onthisday.description"))
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular, .accessoryCircular])
    }
}

struct OnThisDayEntry: TimelineEntry {
    let date: Date
}

/// One entry and no refresh: the app reloads the timelines when the widget is turned on.
struct OnThisDayTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> OnThisDayEntry {
        OnThisDayEntry(date: .now)
    }

    func getSnapshot(in context: Context, completion: @escaping (OnThisDayEntry) -> Void) {
        completion(OnThisDayEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<OnThisDayEntry>) -> Void) {
        completion(Timeline(entries: [OnThisDayEntry(date: .now)], policy: .never))
    }
}

/// The widget while it is turned off: the calendar symbol and, where it fits, the hint to turn it on.
struct OnThisDayOffView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .accessibilityElement(children: .combine)
            .accessibilityLabel(L10n.string("widget.onthisday.off"))
            .containerBackground(for: .widget) {
                if family == .accessoryCircular {
                    AccessoryWidgetBackground()
                } else {
                    Color.clear
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .accessoryCircular:
            Image(systemName: "calendar")
                .font(.title2)
        case .accessoryRectangular:
            Label(L10n.string("widget.onthisday.off"), systemImage: "calendar")
                .font(.caption)
                .lineLimit(3)
        default:
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: "calendar")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text(L10n.string("widget.onthisday.off"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
