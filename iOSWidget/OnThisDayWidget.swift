import OnThisDayWidgetCore
import OnThisDayWidgetUI
import PhotosCore
import SwiftUI
import WidgetKit

/// The widgets of the iOS app and of the macOS app: the same sources, the same rules. The Lock Screen families exist
/// only on iOS. The views are in OnThisDayWidgetUI; this file holds only the configurations and the provider.
@main
struct EncryptedMemoriesWidgets: WidgetBundle {
    var body: some Widget {
        OnThisDayWidget()
        #if os(iOS)
            OnThisDayLockScreenWidget()
        #endif
    }
}

/// Today's On This Day photos in a Home Screen or desktop widget, one at a time, over the On This Day artwork. The
/// widget reads only the sealed folder that the app writes while the switch in its privacy settings is on.
struct OnThisDayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: OnThisDayWidgetLocation.widgetKind, provider: OnThisDayTimelineProvider()) { entry in
            OnThisDayWidgetEntryView(entry: entry)
        }
        .configurationDisplayName(OnThisDayCopy.title)
        .description(L10n.string("widget.onthisday.description"))
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        // The artwork and the photo are the content; the system must not replace them with a plain background. This
        // makes the widget ineligible where a removable background is required, so the Lock Screen families have their
        // own widget.
        .containerBackgroundRemovable(false)
        #if os(iOS)
            // iOS can show this widget on a Mac of the same Apple Account. This only lowers the offer in that gallery;
            // it blocks nothing. The API does not exist on macOS, so the macOS widget compiles without it.
            .disfavoredLocations([.iPhoneWidgetsOnMac], for: [.systemSmall, .systemMedium, .systemLarge])
        #endif
    }
}

#if os(iOS)
    /// The Lock Screen widget: never a photo, only the calendar symbol with the number of years, the capture date of
    /// another day's photo, or the state's text.
    struct OnThisDayLockScreenWidget: Widget {
        var body: some WidgetConfiguration {
            StaticConfiguration(
                kind: OnThisDayWidgetLocation.lockScreenWidgetKind, provider: OnThisDayTimelineProvider()
            ) { entry in
                OnThisDayWidgetEntryView(entry: entry)
            }
            .configurationDisplayName(OnThisDayCopy.title)
            .description(L10n.string("widget.onthisday.description"))
            .supportedFamilies([.accessoryRectangular, .accessoryCircular, .accessoryInline])
        }
    }
#endif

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
