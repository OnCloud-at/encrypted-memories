import PhotosCore
import TimelineCore

/// Every visible and spoken text of On This Day, so iPhone, iPad and Mac say the same.
enum OnThisDayText {
    static var title: String { L10n.string("onthisday.title") }
    static var newMemories: String { L10n.string("onthisday.new_memories_a11y") }
    static var noMemories: String { L10n.string("onthisday.no_memories") }
    static var targetUnavailable: String { L10n.string("onthisday.target_unavailable") }
    static var showInLibrary: String { L10n.string("onthisday.show_in_library") }
    static var play: String { L10n.string("onthisday.play") }
    static var pause: String { L10n.string("viewer.video_pause_a11y") }
    static var loading: String { L10n.string("loading.content") }
    static var previous: String { L10n.string("a11y.previous_photo") }
    static var next: String { L10n.string("a11y.next_photo") }

    /// "Photo" or "Video", the words that VoiceOver also reads for a tile of the library grid.
    static func kind(of item: PhotoItem) -> String {
        L10n.string(item.isVideo ? "a11y.video" : "a11y.photo")
    }

    static func yearsAgo(_ years: Int) -> String {
        L10n.string("onthisday.years_ago \(years)")
    }

    static func position(_ position: OnThisDayPosition) -> String {
        L10n.string("a11y.grid.position \(position.index + 1) \(position.count)")
    }
}
