/// The On This Day texts that the app's area and the iOS widget both show, so both say the same.
public enum OnThisDayCopy {
    public static var title: String { L10n.string("onthisday.title") }
    public static var noMemories: String { L10n.string("onthisday.no_memories") }

    public static func yearsAgo(_ years: Int) -> String {
        L10n.string("onthisday.years_ago \(years)")
    }
}
