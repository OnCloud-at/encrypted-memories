import ImageIO
import OnThisDayWidgetCore
import PhotosCore
import SwiftUI
import WidgetKit
import XCTest

/// The text of the Home Screen widget at every text size, in English and German: whole, never cut. Dynamic Type exists
/// only on iOS, so this test lives in the iOS app tests, which compile the widget views (OnThisDayWidgetUI) themselves.
/// A text is cut when the system shows fewer lines than the sentence needs ("Keine Erinner…"), or breaks a word that
/// does not fit its width.
@MainActor
final class OnThisDayWidgetHomeScreenTextTests: XCTestCase {
    /// One text state of the Home Screen card, in one language.
    struct State {
        let name: String
        let kind: OnThisDayWidgetScene.Kind
        /// The shown text, and the font that the card draws it in.
        let text: String
        let font: Font
        /// Whether the card draws this state over a photo: then a scrim lies under the label, and otherwise none does.
        /// Decided here from the state, not from the card's own rule for it.
        var hasScrim = false
        /// Whether this is the sample of the widget gallery, which shows its mark beside its text and hides it below a
        /// smaller side.
        var isSample = false

        /// The smallest side in points at which the card draws the mark of this state.
        var markFrom: CGFloat {
            isSample
                ? OnThisDayWidgetHomeScreenTextTests.minimumSampleMarkSide
                : OnThisDayWidgetHomeScreenTextTests.minimumMarkSide
        }
    }

    struct Device {
        let name: String
        let family: WidgetFamily
        /// The width and height of the whole widget in points; the content margin comes off it.
        let size: CGSize
    }

    /// The sizes in points at which the system lays out the Home Screen families, from the table of Apple's Human
    /// Interface Guidelines for widgets (developer.apple.com/design/human-interface-guidelines/widgets, "Specifications"):
    /// every iPhone screen size from the 320 x 568 screen (and Display Zoom) up, and the "canvas" of every iPad. The
    /// system renders an iPad widget at its canvas size and scales it down for the screen. The smallest family
    /// is 141 points, on the 320 x 568 iPhone screen and on the 744 x 1133 and 768 x 1024 iPad.
    static let smallSizes: [CGFloat] = [141, 146, 148, 150, 155, 158, 159, 162, 169, 170, 188]
    static let mediumSizes: [CGSize] = [
        CGSize(width: 292, height: 141), CGSize(width: 305.5, height: 141), CGSize(width: 320.5, height: 146),
        CGSize(width: 321, height: 148), CGSize(width: 327.5, height: 150), CGSize(width: 329, height: 155),
        CGSize(width: 338, height: 158), CGSize(width: 342, height: 155), CGSize(width: 348, height: 157),
        CGSize(width: 350, height: 162), CGSize(width: 360, height: 169), CGSize(width: 364, height: 170),
        CGSize(width: 378.5, height: 170), CGSize(width: 412, height: 188),
    ]
    static let largeSizes: [CGSize] = [
        CGSize(width: 292, height: 311), CGSize(width: 305.5, height: 305.5), CGSize(width: 320.5, height: 320.5),
        CGSize(width: 321, height: 324), CGSize(width: 327.5, height: 327.5), CGSize(width: 329, height: 345),
        CGSize(width: 338, height: 354), CGSize(width: 342, height: 342), CGSize(width: 348, height: 357),
        CGSize(width: 350, height: 350), CGSize(width: 360, height: 379), CGSize(width: 364, height: 382),
        CGSize(width: 378.5, height: 378.5), CGSize(width: 412, height: 412),
    ]

    static let devices: [Device] =
        smallSizes.map { Device(name: "small-\(label($0))", family: .systemSmall, size: CGSize(width: $0, height: $0)) }
        + mediumSizes.map {
            Device(name: "medium-\(label($0.width))x\(label($0.height))", family: .systemMedium, size: $0)
        }
        + largeSizes.map {
            Device(name: "large-\(label($0.width))x\(label($0.height))", family: .systemLarge, size: $0)
        }

    private static func label(_ points: CGFloat) -> String { String(format: "%g", Double(points)) }

    /// The widgets that the evidence renders show: the smallest and two larger small widgets, two medium ones and
    /// two large ones.
    static let exportedDevices = [
        "small-141", "small-148", "small-170", "medium-292x141", "medium-321x148", "large-292x311", "large-321x324",
    ]

    /// The smallest side in points at which the calendar mark beside a state's text is drawn: there it sits alone in an
    /// empty corner under a block of text, and a small one reads as something left over. Measured on every state,
    /// widget size and text size, such a mark is 15 points or smaller (47 layouts of 1 to 9 points, 87 of 11 to 15
    /// points) or 20 points or larger; 16 lies in that gap.
    static let minimumMarkSide: CGFloat = 16

    /// The same for the sample of the widget gallery: its mark sits next to the label as an icon and reads as one from
    /// 10 points. Its marks of 11 to 15 points (48 layouts) stay, its marks of 1 to 9 points (54 layouts) are specks.
    static let minimumSampleMarkSide: CGFloat = 10

    static let languages: [(name: String, locale: Locale)] = [
        ("en", Locale(identifier: "en_US")), ("de", Locale(identifier: "de_DE")),
    ]

    /// The widgets of the text check: the smallest and the largest size of each family. The smallest small widget
    /// (141 points) is where the German hints are cut first.
    static let checkedDevices = [
        "small-141", "small-188", "medium-292x141", "medium-412x188", "large-292x311", "large-412x412",
    ]

    /// The text sizes of the text check: the smallest, the limit of the small widget (xxLarge), the limit of the
    /// medium and the large widget (xxxLarge), and the largest accessibility size, where the text was cut before the
    /// limits existed. The text grows with the text size up to the limit, so a cut shows first at the limit; above
    /// it, the card draws the text at the limit.
    static let textSizes: [DynamicTypeSize] = [.xSmall, .xxLarge, .xxxLarge, .accessibility5]

    // MARK: Texts

    static func bundle(_ language: String) -> Bundle {
        Bundle(path: L10n.resourceBundle.path(forResource: language, ofType: "lproj")!)!
    }

    static func text(_ key: String, _ language: String) -> String {
        bundle(language).localizedString(forKey: key, value: nil, table: nil)
    }

    static func yearsAgo(_ years: Int, _ language: String) -> String {
        String(
            localized: String.LocalizationValue("onthisday.years_ago \(years)"), bundle: bundle(language),
            locale: Locale(identifier: language))
    }

    static func photo() -> CGImage {
        let source = CGImageSourceCreateWithData(widgetSampleJPEG() as CFData, nil)!
        return CGImageSourceCreateImageAtIndex(source, 0, nil)!
    }

    /// A capture day of September 28, 2023 (the day is known; the longest abbreviated month of the two languages), and
    /// one of February 2024 (a stored February 28 can be a photo of the 29th, so only the month and the year show).
    static func captureDays() -> (day: OnThisDayWidgetCaptureDay, month: OnThisDayWidgetCaptureDay) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let september = calendar.date(from: DateComponents(year: 2026, month: 9, day: 28))!
        let february = calendar.date(from: DateComponents(year: 2026, month: 2, day: 28))!
        return (
            OnThisDayWidgetCaptureDay(storedDay: september, yearsAgo: 3, calendar: calendar)!,
            OnThisDayWidgetCaptureDay(storedDay: february, yearsAgo: 2, calendar: calendar)!
        )
    }

    /// Every text state of the Home Screen card in `language`: the hints, the title, and the label of a photo.
    static func states(language: String, locale: Locale) -> [State] {
        let days = captureDays()
        let message = OnThisDayWidgetSceneContent.messageFont
        let label = OnThisDayWidgetSceneContent.labelFont
        func hint(_ name: String, _ key: String) -> State {
            let text = Self.text(key, language)
            return State(name: name, kind: .message(text), text: text, font: message)
        }
        func photo(_ name: String, _ text: String) -> State {
            State(name: name, kind: .photo(Self.photo(), label: text), text: text, font: label, hasScrim: true)
        }
        let title = text("onthisday.title", language)
        return [
            hint("no-memories", "onthisday.no_memories"),
            hint("open-app", "widget.onthisday.open_app"),
            hint("no-earlier-photos", OnThisDayWidgetText.noEarlierPhotosKey),
            hint("off", "widget.off"),
            State(name: "title", kind: .title(title), text: title, font: label),
            photo("years-3", yearsAgo(3, language)),
            photo("years-12", yearsAgo(12, language)),
            photo("capture-date", days.day.label(locale: locale)),
            photo("capture-month", days.month.label(locale: locale)),
            State(
                name: "sample", kind: .sample(yearsAgo: 1, label: yearsAgo(1, language)),
                text: yearsAgo(1, language), font: label, hasScrim: true, isSample: true),
        ]
    }

    // MARK: Layout

    /// The frames of the card text and of the scrim under it, in the coordinates of the widget, when `scene` is laid
    /// out in `size` at `textSize`.
    static func laidOutFrames(
        scene: OnThisDayWidgetScene, size: CGSize, textSize: DynamicTypeSize
    ) -> [OnThisDayWidgetPart: CGRect] {
        let recorder = AnchorFrameRecorder<OnThisDayWidgetPart>()
        let content = ZStack {
            OnThisDayWidgetBackdrop(scene: scene)
            OnThisDayWidgetSceneContent(scene: scene).padding(OnThisDayWidgetRoot.testContentMargin)
        }
        .frame(width: size.width, height: size.height)
        .dynamicTypeSize(textSize)
        layout(recorder.recording(content, key: OnThisDayWidgetPartFrames.self), size: size)
        return recorder.frames
    }

    /// Lays `view` out in `size`.
    static func layout<V: View>(_ view: V, size: CGSize) {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(size)
        _ = renderer.cgImage
    }

    /// The size of `text` in `font` at `textSize` without a line limit: in a column of `width` points, or on one line.
    static func wholeSize(_ text: String, font: Font, textSize: DynamicTypeSize, width: CGFloat?) -> CGSize {
        let recorder = AnchorFrameRecorder<OnThisDayWidgetPart>()
        let view = Text(text).font(font)
            .fixedSize(horizontal: width == nil, vertical: true)
            .anchorPreference(key: OnThisDayWidgetPartFrames.self, value: .bounds) { [.text: $0] }
            .frame(width: width, alignment: .leading)
            .dynamicTypeSize(textSize)
        layout(recorder.recording(view, key: OnThisDayWidgetPartFrames.self), size: CGSize(width: 900, height: 900))
        return recorder.frames[.text]?.size ?? .zero
    }

    /// How the card lays out the text of `state` in `device` at `textSize`.
    enum Outcome: Equatable {
        /// The laid-out text is as tall as the whole sentence needs at the size that the card draws it in.
        case whole
        /// The card shrank the text; it is still as tall as the whole sentence needs at the minimum scale.
        case shrunk
        /// The system shows fewer lines than the sentence needs, or breaks a word of it.
        case cut(String)
        /// The card draws the text larger than the card's text size limit allows.
        case tooLarge(String)
        /// A photo's label reaches above the scrim that keeps it legible on a bright photo.
        case offScrim(String)
        /// The calendar mark is smaller than the smallest side at which it is drawn.
        case speck(String)
        /// The text leaves room for the calendar mark and the card draws none.
        case noMark(String)
    }

    static func outcome(of state: State, in device: Device, at textSize: DynamicTypeSize) -> Outcome {
        let scene = OnThisDayWidgetScene(family: device.family, kind: state.kind)
        let frames = laidOutFrames(scene: scene, size: device.size, textSize: textSize)
        guard let laidOut = frames[.text] else { return .cut("no text") }
        // The card draws text no larger than its limit; the laid-out text is measured against that size.
        let drawn = min(textSize, scene.cardTextSizeLimit)
        let scale = OnThisDayWidgetSceneContent.cardTextMinimumScale
        let whole = wholeSize(state.text, font: state.font, textSize: drawn, width: laidOut.width).height
        let shrunkWhole =
            wholeSize(state.text, font: state.font, textSize: drawn, width: laidOut.width / scale).height * scale
        if laidOut.height > whole + 0.5 { return .tooLarge("height \(laidOut.height) of \(whole)") }
        if laidOut.height < shrunkWhole - 0.5 { return .cut("height \(laidOut.height) of \(shrunkWhole)") }
        // A word, or a part of a hyphenated word, wider than the column is broken by the system.
        let parts = state.text.split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
        for part in parts {
            let width = wholeSize(part, font: state.font, textSize: drawn, width: nil).width * scale
            if width > laidOut.width + 0.5 { return .cut("\(part) is \(width) wide in \(laidOut.width)") }
        }
        // The calendar mark is absent or at least `markFrom` points: a smaller mark is a speck.
        let mark = frames[.mark].flatMap { $0.width > 0.5 ? $0 : nil }
        if let mark, min(mark.width, mark.height) < state.markFrom - 0.5 {
            return .speck("mark \(mark.width) x \(mark.height)")
        }
        // The mark is drawn where the text leaves room for it: under a state's text (the room is what the text leaves
        // of the height) and beside the sample's text (what it leaves of the width), less the two gaps of the stack
        // (text to spacer, spacer to mark), and no larger than the mark's own largest side. A margin of 2 points
        // keeps the rounding of the layout out of the comparison.
        let margin = OnThisDayWidgetRoot.testContentMargin
        let content = CGSize(width: device.size.width - 2 * margin, height: device.size.height - 2 * margin)
        let room =
            state.isSample
            ? content.width - laidOut.width - 2 * OnThisDayWidgetSceneContent.markSpacing
            : content.height - laidOut.height - 2 * OnThisDayWidgetSceneContent.markSpacing
        let expected = min(OnThisDayWidgetMark.share * min(content.width, content.height), room)
        let hasMark = !state.hasScrim || state.isSample
        if hasMark, mark == nil, expected >= state.markFrom + 2 {
            return .noMark("room for a mark of \(expected) points, none drawn")
        }
        // The scrim grows with the label, and stops growing where the label stops.
        // A photo card has a scrim under its label; a card without a photo has none.
        if state.hasScrim {
            guard let scrim = frames[.scrim],
                let reference = laidOutFrames(scene: scene, size: device.size, textSize: drawn)[.scrim]
            else { return .offScrim("no scrim") }
            if abs(scrim.height - reference.height) > 0.5 {
                return .tooLarge("scrim \(scrim.height) high, \(reference.height) at the limit")
            }
            if laidOut.minY < scrim.minY - 0.5 {
                return .offScrim("label top \(laidOut.minY), scrim top \(scrim.minY)")
            }
        } else if frames[.scrim] != nil {
            return .offScrim("a scrim under a text without a photo")
        }
        return laidOut.height < whole - 0.5 ? .shrunk : .whole
    }

    // MARK: Tests

    /// No text of the Home Screen card is cut at any text size, in either language, in any family: the cut text
    /// "Keine Erinner…" of the small widget at the largest accessibility size, and every other state's text.
    func testNoHomeScreenTextIsCutAtAnyTextSize() {
        var failures: [String] = []
        var shrunk: [String] = []
        var checked = 0
        let devices = Self.devices.filter { Self.checkedDevices.contains($0.name) }
        XCTAssertEqual(devices.count, Self.checkedDevices.count)
        for language in Self.languages {
            for state in Self.states(language: language.name, locale: language.locale) {
                for device in devices {
                    for textSize in Self.textSizes {
                        checked += 1
                        let name = "\(state.name)-\(language.name)-\(device.name)-\(textSize)"
                        switch Self.outcome(of: state, in: device, at: textSize) {
                        case .whole: break
                        case .shrunk: shrunk.append(name)
                        case .cut(let reason): failures.append("\(name): cut, \(reason)")
                        case .tooLarge(let reason): failures.append("\(name): too large, \(reason)")
                        case .offScrim(let reason): failures.append("\(name): off the scrim, \(reason)")
                        case .speck(let reason): failures.append("\(name): speck, \(reason)")
                        case .noMark(let reason): failures.append("\(name): no mark, \(reason)")
                        }
                    }
                }
            }
        }
        print("SHRUNK-BEGIN\n\(shrunk.joined(separator: "\n"))\nSHRUNK-END")
        XCTAssertEqual(checked, 2 * 10 * Self.checkedDevices.count * Self.textSizes.count)
        XCTAssertTrue(failures.isEmpty, "\(failures.count) bad texts:\n" + failures.joined(separator: "\n"))
    }

    /// The text size limit of each family: the small widget stops at xxLarge, because at 141 points the German hint to
    /// turn widgets on is cut at xxxLarge, and the medium and the large widget stop at xxxLarge. A lower limit shrinks
    /// the text without a cut, so the test above cannot see it.
    func testEachFamilyLimitsTheCardTextSizeToItsValue() {
        let expected: [(family: WidgetFamily, limit: DynamicTypeSize)] = [
            (.systemSmall, .xxLarge), (.systemMedium, .xxxLarge), (.systemLarge, .xxxLarge),
        ]
        for item in expected {
            let scene = OnThisDayWidgetScene(family: item.family, kind: .message(""))
            XCTAssertEqual(scene.cardTextSizeLimit, item.limit, "\(item.family)")
        }
    }

    /// The smallest side of the calendar mark is the value that the test above checks against.
    func testTheCalendarMarkHasItsMinimumSide() {
        XCTAssertEqual(OnThisDayWidgetMark.minimumSide, Self.minimumMarkSide)
        XCTAssertEqual(OnThisDayWidgetMark.sampleMinimumSide, Self.minimumSampleMarkSide)
    }

    /// The renders of the evidence: every state in both languages on the small, the medium and the large widgets, at
    /// the default text size, one step above it (xLarge) and the largest accessibility size, in light and dark.
    /// Written to `ON_THIS_DAY_WIDGET_RENDER_DIR` when it is set. The assertions of the other tests guard the layout;
    /// these renders are the evidence that a person looks at.
    func testExportTheRendersOfEveryStateAsEvidence() throws {
        guard WidgetPixelStats.exportDirectory != nil else { return }
        for language in Self.languages {
            for state in Self.states(language: language.name, locale: language.locale) {
                for device in Self.devices where Self.exportedDevices.contains(device.name) {
                    let textSizes: [(String, DynamicTypeSize)] = [
                        ("default", .large), ("xlarge", .xLarge), ("largest", .accessibility5),
                    ]
                    for (sizeName, textSize) in textSizes {
                        for (schemeName, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                            let scene = OnThisDayWidgetScene(family: device.family, kind: state.kind)
                            let content = ZStack {
                                OnThisDayWidgetBackdrop(scene: scene)
                                OnThisDayWidgetSceneContent(scene: scene)
                                    .padding(OnThisDayWidgetRoot.testContentMargin)
                            }
                            .dynamicTypeSize(textSize)
                            .environment(\.colorScheme, scheme)
                            let stats = try WidgetPixelStats.render(content, size: device.size)
                            try stats.export(
                                named: "\(state.name)-\(language.name)-\(device.name)-\(sizeName)-\(schemeName)",
                                to: WidgetPixelStats.exportDirectory)
                        }
                    }
                }
            }
        }
    }
}
