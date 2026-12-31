import Foundation
import PhotosCore

/// Derives the two-line center title for the viewer top bar.
///
/// Line one prefers location, then capture date/time, then filename, and finally a localized fallback.
/// Line two shows date/time with location when available; otherwise it shows the position.
///
/// Pure value type so it is unit-testable without any view layer.
public struct ViewerTitle: Equatable, Sendable {
    public let line1: String
    public let line2: String
    public let reservesLocationLine: Bool

    public let accessibilityPosition: String?

    public init(
        line1: String, line2: String, reservesLocationLine: Bool = false, accessibilityPosition: String? = nil
    ) {
        self.line1 = line1
        self.line2 = line2
        self.reservesLocationLine = reservesLocationLine
        self.accessibilityPosition = accessibilityPosition
    }
}

/// How much the title says where the viewer shows it.
public enum ViewerTitleLayout: Sendable {
    /// Two lines: the place or the date, then the date or the position.
    case full
    /// Place and date on a mobile toolbar, with the position available to VoiceOver.
    case dateAndPlace
    /// The position alone, because the viewer's details show the date, the time and the place (the folded layout).
    case position
}

public enum ViewerTitleFormatter {
    /// - Parameters:
    ///   - captureDate: capture date/time, if known.
    ///   - index: zero-based index of the current item in the library.
    ///   - total: total item count.
    ///   - locationName: reverse-geocoded POI/location name, if already available (never blocks on it). A name of
    ///     whitespace alone counts as no name.
    ///   - filename: original filename, used only as a date-less fallback.
    ///   - locale: user/app locale - drives date wording ("um") and the "von"/"of" connector.
    public static func make(
        captureDate: Date?,
        index: Int,
        total: Int,
        locationName: String? = nil,
        locationIsResolving: Bool = false,
        filename: String? = nil,
        layout: ViewerTitleLayout = .full,
        locale: Locale = .current
    ) -> ViewerTitle {
        let position = positionString(index: index, total: total, locale: locale)
        // Localized via the same `locale` parameter the rest of this formatter honors (kept locale-driven
        // rather than bundle-driven so the formatter stays deterministically unit-testable per locale).
        let name = filename.flatMap { $0.isEmpty ? nil : $0 } ?? (isGerman(locale) ? "Foto" : "Photo")
        switch layout {
        case .full, .dateAndPlace: break
        case .position: return ViewerTitle(line1: position, line2: "")
        }
        let showsPosition = layout == .full
        let dateTime = captureDate.map { dateTimeString($0, locale: locale, includesSeconds: showsPosition) }
        let place = PlaceNameText.displayable(locationName)
        if place != nil || locationIsResolving {
            let subtitle = showsPosition ? dateTime.map { "\($0) · \(position)" } ?? position : dateTime ?? ""
            return ViewerTitle(
                line1: place ?? " ", line2: subtitle, reservesLocationLine: place == nil,
                accessibilityPosition: showsPosition ? nil : position
            )
        }
        return ViewerTitle(
            line1: dateTime ?? name, line2: showsPosition ? position : "",
            accessibilityPosition: showsPosition ? nil : position
        )
    }

    /// The mobile toolbar uses minute precision. The fuller Mac title retains seconds.
    static func dateTimeString(_ date: Date, locale: Locale, includesSeconds: Bool) -> String {
        let datePart = date.formatted(.dateTime.day().month(.wide).year().locale(locale))
        let timeStyle = ViewerInfoCaptureFormat.time.locale(locale)
        if includesSeconds {
            let connector = isGerman(locale) ? " um " : " · "
            return datePart + connector + date.formatted(timeStyle.second())
        }
        return datePart + ", " + date.formatted(timeStyle)
    }

    /// "4.454 von 35.666" (German) / "4,454 of 35,666" (English). Index is presented 1-based.
    static func positionString(index: Int, total: Int, locale: Locale) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = locale
        let current = formatter.string(from: NSNumber(value: index + 1)) ?? "\(index + 1)"
        let count = formatter.string(from: NSNumber(value: total)) ?? "\(total)"
        let connector = isGerman(locale) ? "von" : "of"
        return "\(current) \(connector) \(count)"
    }

    private static func isGerman(_ locale: Locale) -> Bool {
        locale.language.languageCode?.identifier == "de"
    }
}
