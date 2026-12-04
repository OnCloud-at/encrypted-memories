import Foundation
import PhotosCore
import TimelineCore

/// Every visible and spoken text of On This Day, so iPhone, iPad and Mac say the same.
enum OnThisDayText {
    static var title: String { OnThisDayCopy.title }
    static var newMemories: String { L10n.string("onthisday.new_memories_a11y") }
    static var noMemories: String { OnThisDayCopy.noMemories }
    static var targetUnavailable: String { L10n.string("onthisday.target_unavailable") }
    static var showInLibrary: String { L10n.string("onthisday.show_in_library") }
    static var play: String { L10n.string("onthisday.play") }
    static var pause: String { L10n.string("viewer.video_pause_a11y") }
    static var loadingMemories: String { L10n.string("onthisday.loading_memories") }
    static var noEarlierPhotos: String { L10n.string("onthisday.no_earlier_photos") }
    static var hideMemory: String { L10n.string("onthisday.hide_memory") }
    static var memoryHidden: String { L10n.string("onthisday.memory_hidden") }
    static var hiddenMemories: String { L10n.string("onthisday.hidden_memories") }
    static var noHiddenMemories: String { L10n.string("onthisday.no_hidden_memories") }
    static var showAgain: String { L10n.string("onthisday.show_again") }
    static var showAllAgain: String { L10n.string("onthisday.show_all_again") }
    static var hiddenFooter: String { L10n.string("onthisday.hidden_footer") }
    static var previous: String { L10n.string("a11y.previous_photo") }
    static var next: String { L10n.string("a11y.next_photo") }

    /// "Photo" or "Video", the words that VoiceOver also reads for a tile of the library grid.
    static func kind(of item: PhotoItem) -> String {
        L10n.string(item.isVideo ? "a11y.video" : "a11y.photo")
    }

    static func yearsAgo(_ years: Int) -> String {
        OnThisDayCopy.yearsAgo(years)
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
        self.control(control, naming: yearsAgo(stack.yearsAgo))
    }

    /// The name of a control for VoiceOver with what it acts on, for example "Show Again, Nov 28, 2025".
    static func control(_ control: String, naming subject: String) -> String {
        L10n.string("onthisday.control_of_year \(control) \(subject)")
    }

    /// The day of a hidden memory in the Settings list, and the name of its Show Again button for VoiceOver.
    static func hiddenDay(_ captureTime: Date) -> String {
        captureTime.formatted(.dateTime.day().month().year())
    }

    static func showAgainLabel(_ photo: OnThisDayHiddenSet.HiddenPhoto) -> String {
        control(showAgain, naming: hiddenDay(photo.captureTime))
    }

    /// When the next memories come, in the calendar and time zone of the shown memories. The day comes without its
    /// year, for example "Next memories on December 3", only when it lies in the year of `today`, the shown day, and
    /// after it. A day of a later year shows its year, for example "Next memories on December 3, 2027", and so does a
    /// day whose month and day are on or before those of `today`: the year keeps it from reading as a past date, as
    /// today, or as a day of this year that this year lacks (February 29 on February 28 of a common year). Without
    /// `today` the year always shows.
    static func nextMemories(on day: Date, today: Date?, calendar: Calendar) -> String {
        var style = Date.FormatStyle.dateTime.month(.wide).day()
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        guard let today, isInYear(of: today, day, in: calendar),
            isLater(day, thanDayOfYearOf: today, in: calendar)
        else {
            return L10n.string("onthisday.next_memories_with_year \(day.formatted(style.year()))")
        }
        return L10n.string("onthisday.next_memories \(day.formatted(style))")
    }

    /// True when `day` lies in the calendar year (and era) of `other`.
    private static func isInYear(of other: Date, _ day: Date, in calendar: Calendar) -> Bool {
        let parts: Set<Calendar.Component> = [.era, .year]
        return calendar.dateComponents(parts, from: day) == calendar.dateComponents(parts, from: other)
    }

    /// True when `day` is after `other` within a calendar year: by month, then leap month, then day. The leap month of
    /// a lunisolar calendar follows the month of the same number.
    private static func isLater(_ day: Date, thanDayOfYearOf other: Date, in calendar: Calendar) -> Bool {
        func position(_ date: Date) -> [Int] {
            let parts = calendar.dateComponents([.month, .day, .isLeapMonth], from: date)
            return [parts.month ?? 0, parts.isLeapMonth == true ? 1 : 0, parts.day ?? 0]
        }
        return position(other).lexicographicallyPrecedes(position(day))
    }

    static func position(_ position: OnThisDayPosition) -> String {
        L10n.string("a11y.grid.position \(position.index + 1) \(position.count)")
    }
}
