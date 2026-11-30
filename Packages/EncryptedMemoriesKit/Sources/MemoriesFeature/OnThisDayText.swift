import Foundation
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
    static var loadingMemories: String { L10n.string("onthisday.loading_memories") }
    static var noEarlierPhotos: String { L10n.string("onthisday.no_earlier_photos") }
    static var previous: String { L10n.string("a11y.previous_photo") }
    static var next: String { L10n.string("a11y.next_photo") }

    /// "Photo" or "Video", the words that VoiceOver also reads for a tile of the library grid.
    static func kind(of item: PhotoItem) -> String {
        L10n.string(item.isVideo ? "a11y.video" : "a11y.photo")
    }

    static func yearsAgo(_ years: Int) -> String {
        L10n.string("onthisday.years_ago \(years)")
    }

    /// What VoiceOver reads for a card: its year, its kind and the photo's own capture day in the calendar and time
    /// zone of the shown memories. On February 28 of a common year a leap-day photo says February 29.
    static func card(_ item: PhotoItem, yearsAgo years: Int, calendar: Calendar) -> String {
        var style = Date.FormatStyle.dateTime.day().month(.wide).year()
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return "\(yearsAgo(years)), \(kind(of: item)), \(item.captureTime.formatted(style))"
    }

    /// The name of a stack's control for VoiceOver: the control and the year of its stack, so the controls of two years
    /// are told apart.
    static func control(_ control: String, of stack: OnThisDayStack) -> String {
        L10n.string("onthisday.control_of_year \(control) \(yearsAgo(stack.yearsAgo))")
    }

    /// When the next memories come: the day without its year, in the calendar and time zone of the shown memories,
    /// for example "Next memories on December 3".
    static func nextMemories(on day: Date, calendar: Calendar) -> String {
        var style = Date.FormatStyle.dateTime.month(.wide).day()
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return L10n.string("onthisday.next_memories \(day.formatted(style))")
    }

    static func position(_ position: OnThisDayPosition) -> String {
        L10n.string("a11y.grid.position \(position.index + 1) \(position.count)")
    }
}
