import DesignSystemCore
import OnThisDayWidgetCore
import PhotosCore
import SwiftUI
import WidgetKit
import XCTest

@testable import OnThisDayWidgetUI

/// Every state of the Home Screen and desktop widget draws an image: the artwork, or a photo over it. The test
/// renders the root's composed view (ImageRenderer does not draw `containerBackground(for: .widget)`) in every
/// family, appearance and redaction, composites it over black and checks the pixels.
@MainActor
final class OnThisDayWidgetRenderTests: XCTestCase {
    static let families: [(name: String, family: WidgetFamily, size: CGSize)] = [
        ("small", .systemSmall, CGSize(width: 170, height: 170)),
        ("medium", .systemMedium, CGSize(width: 364, height: 170)),
        ("large", .systemLarge, CGSize(width: 364, height: 382)),
    ]
    static let schemes: [(name: String, scheme: ColorScheme)] = [("light", .light), ("dark", .dark)]
    static let redactions: [(name: String, reasons: RedactionReasons)] = [
        ("none", []), ("placeholder", .placeholder), ("privacy", .privacy),
    ]

    static func entry(_ content: OnThisDayWidgetContent, photoIndex: Int? = nil) -> OnThisDayEntry {
        OnThisDayEntry(date: .now, content: content, photoIndex: photoIndex)
    }

    /// December 4, 2023: the capture day of a photo of December 4, 2026, three years earlier.
    static var captureDay: OnThisDayWidgetCaptureDay {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let stored = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4))!
        return OnThisDayWidgetCaptureDay(storedDay: stored, yearsAgo: 3, calendar: calendar)!
    }

    /// Each state that the widget can show, the gallery's sample and another day's photo included.
    static var states: [(name: String, entry: OnThisDayEntry)] {
        let photo = OnThisDayWidgetPhoto(
            yearsAgo: 3, jpeg: widgetSampleJPEG(), linkToken: "token", captureDay: captureDay)
        let undecodable = OnThisDayWidgetPhoto(
            yearsAgo: 3, jpeg: Data([0xFF, 0xD8, 0x00, 0x01]), linkToken: "token", captureDay: captureDay)
        return [
            ("photo", entry(.photos([photo]), photoIndex: 0)),
            ("other-day-photo", entry(.otherDayPhotos([photo]), photoIndex: 0)),
            ("photo-undecodable", entry(.photos([undecodable]), photoIndex: 0)),
            ("other-day-photo-undecodable", entry(.otherDayPhotos([undecodable]), photoIndex: 0)),
            ("gallery-sample", .gallerySample),
            ("preparing", entry(.preparing)),
            ("locked", entry(.locked)),
            ("openApp", entry(.openApp)),
            ("noMemories", entry(.noMemories)),
            ("noEarlierPhotos", entry(.noEarlierPhotos)),
            ("off", entry(.off)),
        ]
    }

    func testEveryStateDrawsAnImageInEveryFamilyAppearanceAndRedaction() throws {
        var failures: [String] = []
        var lines: [String] = []
        for state in Self.states {
            for family in Self.families {
                for scheme in Self.schemes {
                    for redaction in Self.redactions {
                        let name = "\(state.name)-\(family.name)-\(scheme.name)-\(redaction.name)"
                        let stats = try WidgetPixelStats.render(
                            OnThisDayWidgetRoot(entry: state.entry, family: family.family).composedForTesting
                                .redacted(reason: redaction.reasons)
                                .environment(\.colorScheme, scheme.scheme),
                            size: family.size)
                        lines.append("\(name): \(stats)")
                        if !stats.isDesignedImage { failures.append("\(name): \(stats)") }
                        try stats.export(named: name, to: WidgetPixelStats.exportDirectory)
                    }
                }
            }
        }
        print("RENDER-STATS-BEGIN\n\(lines.joined(separator: "\n"))\nRENDER-STATS-END")
        XCTAssertTrue(
            failures.isEmpty,
            "\(failures.count) of \(lines.count) renders draw no image:\n\(failures.joined(separator: "\n"))")
    }

    /// The text of every state without a photo, in light and dark mode: white text has a contrast of at least 4.5:1
    /// against every pixel of the artwork behind its frame, and its frame never overlaps the calendar mark. macOS has
    /// no Dynamic Type; the iOS app tests check the largest accessibility text size.
    func testTheTextOnTheArtworkKeepsItsContrastAndStaysOffTheMark() throws {
        let result = try OnThisDayWidgetTextCheck.run(textSize: .large, named: "default-text")
        print("CONTRAST-BEGIN\n\(result.lines.joined(separator: "\n"))\nCONTRAST-END")
        XCTAssertEqual(result.lines.count, 42)
        XCTAssertTrue(
            result.failures.isEmpty,
            "\(result.failures.count) texts fall below 4.5:1 or overlap the mark:\n"
                + result.failures.joined(separator: "\n"))
    }

    /// A photo of another day shows its capture date, never its number of years; today's photo shows its number of
    /// years.
    func testAPhotoOfAnotherDayShowsItsCaptureDateAndTodaysPhotoItsYears() throws {
        let locale = Locale(identifier: "en_US")
        let photo = OnThisDayWidgetPhoto(yearsAgo: 3, jpeg: widgetSampleJPEG(), captureDay: Self.captureDay)
        func label(_ content: OnThisDayWidgetContent) -> String? {
            let scene = OnThisDayWidgetScene(
                entry: Self.entry(content, photoIndex: 0), family: .systemSmall, locale: locale)
            guard case .photo(_, let label) = scene.kind else { return nil }
            return label
        }
        XCTAssertEqual(label(.otherDayPhotos([photo])), "Dec 4, 2023")
        XCTAssertEqual(label(.photos([photo])), OnThisDayCopy.yearsAgo(3))
    }

    /// The view draws the bitmap that its timeline decoded, for today's photo and for a photo of another day, and does
    /// not decode such a photo again: a photo whose JPEG does not decode still draws its timeline's bitmap.
    func testTheViewDrawsTheTimelinesBitmap() throws {
        let bitmap = try XCTUnwrap(
            OnThisDayWidgetPhoto(yearsAgo: 3, jpeg: widgetSampleJPEG()).image, "the sample decodes")
        let photo = OnThisDayWidgetPhoto(yearsAgo: 3, jpeg: Data([0xFF, 0xD8, 0x00, 0x01]), decoded: bitmap)
        let scene = OnThisDayWidgetScene(entry: Self.entry(.photos([photo]), photoIndex: 0), family: .systemSmall)
        guard case .photo(let drawn, _) = scene.kind else {
            XCTFail("the timeline's bitmap is not drawn: \(scene.kind)")
            return
        }
        XCTAssertTrue(drawn === bitmap)

        let otherDay = OnThisDayWidgetPhoto(
            yearsAgo: 3, jpeg: Data([0xFF, 0xD8, 0x00, 0x01]), captureDay: Self.captureDay, decoded: bitmap)
        let otherDayScene = OnThisDayWidgetScene(
            entry: Self.entry(.otherDayPhotos([otherDay]), photoIndex: 0), family: .systemSmall)
        guard case .photo(let drawnOtherDay, _) = otherDayScene.kind else {
            XCTFail("the timeline's bitmap of another day is not drawn: \(otherDayScene.kind)")
            return
        }
        XCTAssertTrue(drawnOtherDay === bitmap)
    }

    /// Preparing and locked show the title and the artwork unredacted: the placeholder redaction changes no pixel.
    func testPreparingAndLockedShowTheTitleUnredacted() throws {
        for state in Self.states where ["preparing", "locked"].contains(state.name) {
            for family in Self.families {
                let root = OnThisDayWidgetRoot(entry: state.entry, family: family.family)
                let plain = try WidgetPixelStats.render(root.composedForTesting, size: family.size)
                let redacted = try WidgetPixelStats.render(
                    root.composedForTesting.redacted(reason: .placeholder), size: family.size)
                XCTAssertEqual(
                    plain.differingShare(from: redacted), 0,
                    "\(state.name)-\(family.name): the redaction changed pixels")
            }
        }
    }

    /// The artwork in each appearance: light, dark, and both with Increase Contrast.
    func testTheArtworkDrawsAnImageInEveryAppearance() throws {
        for isDark in [false, true] {
            for increasedContrast in [false, true] {
                let name = "artwork-\(isDark ? "dark" : "light")\(increasedContrast ? "-increased-contrast" : "")"
                let stats = try WidgetPixelStats.render(
                    OnThisDayWidgetArtworkFill(isDark: isDark, increasedContrast: increasedContrast),
                    size: Self.families[0].size)
                XCTAssertTrue(stats.isDesignedImage, "\(name): \(stats)")
                try stats.export(named: name, to: WidgetPixelStats.exportDirectory)
            }
        }
    }

    /// The artwork uses the brand colours of the app's design system, which the widget does not link.
    func testTheArtworkUsesTheBrandColoursOfTheDesignSystem() {
        let environment = EnvironmentValues()
        XCTAssertEqual(
            OnThisDayWidgetArtworkFill.primary.resolve(in: environment), ProtonColor.primary.resolve(in: environment))
        XCTAssertEqual(
            OnThisDayWidgetArtworkFill.brandMark.resolve(in: environment),
            ProtonColor.brandMark.resolve(in: environment))
    }
}
