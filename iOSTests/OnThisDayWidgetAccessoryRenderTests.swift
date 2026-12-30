import OnThisDayWidgetCore
import PhotosCore
import SwiftUI
import WidgetKit
import XCTest

/// The Lock Screen families exist only on iOS. In every state they draw the calendar symbol, and the placeholder
/// redaction never turns it into a bar. Dynamic Type also exists only on iOS: at the largest accessibility text size
/// the text on the artwork keeps its contrast and stays off the calendar mark. This target compiles the widget views
/// (OnThisDayWidgetUI) itself, because the app does not link them.
@MainActor
final class OnThisDayWidgetAccessoryRenderTests: XCTestCase {
    static let families: [(name: String, family: WidgetFamily, size: CGSize)] = [
        ("circular", .accessoryCircular, CGSize(width: 76, height: 76)),
        ("rectangular", .accessoryRectangular, CGSize(width: 172, height: 76)),
    ]

    static func entry(_ content: OnThisDayWidgetContent, photoIndex: Int? = nil) -> OnThisDayEntry {
        OnThisDayEntry(date: .now, content: content, photoIndex: photoIndex)
    }

    /// December 4, 2023: the capture day of a photo of December 4, 2026, three years earlier.
    static let captureDay: OnThisDayWidgetCaptureDay = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let stored = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4))!
        return OnThisDayWidgetCaptureDay(storedDay: stored, yearsAgo: 3, calendar: calendar)!
    }()

    static let states: [(name: String, entry: OnThisDayEntry)] = [
        ("years", entry(.photos([OnThisDayWidgetPhoto(yearsAgo: 3, jpeg: nil)]), photoIndex: 0)),
        (
            "capture-date",
            entry(
                .otherDayPhotos([OnThisDayWidgetPhoto(yearsAgo: 3, jpeg: nil, captureDay: captureDay)]), photoIndex: 0)
        ),
        ("gallery-sample", .gallerySample),
        ("preparing", entry(.preparing)),
        ("locked", entry(.locked)),
        ("openApp", entry(.openApp)),
        ("noMemories", entry(.noMemories)),
        ("noEarlierPhotos", entry(.noEarlierPhotos)),
        ("off", entry(.off)),
    ]

    /// The text of every Home Screen state without a photo, at the default and the largest accessibility text size,
    /// in light and dark mode: at least 4.5:1 against the artwork behind it, and never on the calendar mark.
    func testTheTextOnTheArtworkKeepsItsContrastAndStaysOffTheMarkAtEveryTextSize() throws {
        for (name, size) in [("default-text", DynamicTypeSize.large), ("largest-text", .accessibility5)] {
            let result = try OnThisDayWidgetTextCheck.run(textSize: size, named: name)
            XCTAssertEqual(result.lines.count, 42, name)
            XCTAssertTrue(result.failures.isEmpty, result.failures.joined(separator: "\n"))
            print("CONTRAST-BEGIN\n\(result.lines.joined(separator: "\n"))\nCONTRAST-END")
        }
    }

    /// In every state both Lock Screen families draw their calendar symbol: inside the symbol's frame, which the
    /// layout reports, at least 20 % of the pixels are drawn, and the placeholder redaction changes none of them. The
    /// redaction bar of a text lies beside the symbol, never in its frame. The system's accessory background is not
    /// part of the measurement.
    func testTheLockScreenFamiliesDrawTheirSymbolInEveryState() throws {
        var failures: [String] = []
        for state in Self.states {
            for family in Self.families {
                let content = OnThisDayWidgetSceneContent(
                    scene: OnThisDayWidgetScene(entry: state.entry, family: family.family))
                let recorder = AnchorFrameRecorder<OnThisDayWidgetPart>()
                // The frame is read in the coordinates of the whole render, as the crop below needs it.
                _ = try WidgetPixelStats.render(
                    recorder.recording(
                        content.frame(width: family.size.width, height: family.size.height),
                        key: OnThisDayWidgetPartFrames.self),
                    size: family.size)
                guard let frame = recorder.frames[.symbol], frame.width >= 4, frame.height >= 4 else {
                    failures.append("\(state.name)-\(family.name): no symbol frame")
                    continue
                }
                let region = frame.integral
                let plain = try WidgetPixelStats.render(content, size: family.size, region: region)
                let redacted = try WidgetPixelStats.render(
                    content.redacted(reason: .placeholder), size: family.size, region: region)
                if plain.drawnShare < 0.2 || redacted.drawnShare < 0.2 || plain.differingShare(from: redacted) > 0 {
                    failures.append("\(state.name)-\(family.name) in \(region): \(plain) / redacted \(redacted)")
                }
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// A photo of another day shows its capture year in the circular family and its capture date in the
    /// rectangular one, never a number of years.
    func testAPhotoOfAnotherDayShowsItsCaptureDateOnTheLockScreen() {
        let locale = Locale(identifier: "en_US")
        let entry = Self.states.first { $0.name == "capture-date" }!.entry
        for family in [WidgetFamily.accessoryCircular, .accessoryRectangular] {
            let scene = OnThisDayWidgetScene(entry: entry, family: family, locale: locale)
            guard case .photoLabel(let short, let long) = scene.kind else {
                XCTFail("\(family): \(scene.kind)")
                continue
            }
            XCTAssertEqual(short, "2023")
            XCTAssertEqual(long, "Dec 4, 2023")
        }
    }

    /// The capture date of another day's photo, in the round and the rectangular family, in English and in Japanese
    /// with the Japanese calendar, at the default and the largest accessibility text size: the symbol draws, the text
    /// lies inside the widget, the rectangular family shows the whole date on one line, and the round family shows the
    /// year with its era, never a bare number.
    func testTheCaptureDateFitsTheLockScreenAtEveryTextSize() throws {
        var japanese = Calendar(identifier: .japanese)
        japanese.timeZone = .gmt
        let storedInJapan = japanese.date(byAdding: .year, value: 3, to: Self.captureDay.start)!
        let japaneseDay = OnThisDayWidgetCaptureDay(storedDay: storedInJapan, yearsAgo: 3, calendar: japanese)!
        let cases: [(name: String, captureDay: OnThisDayWidgetCaptureDay, locale: Locale)] = [
            ("en", Self.captureDay, Locale(identifier: "en_US")),
            ("ja", japaneseDay, Locale(identifier: "ja_JP")),
        ]
        for item in cases {
            let entry = Self.entry(
                .otherDayPhotos([OnThisDayWidgetPhoto(yearsAgo: 3, jpeg: nil, captureDay: item.captureDay)]),
                photoIndex: 0)
            for family in Self.families {
                let scene = OnThisDayWidgetScene(entry: entry, family: family.family, locale: item.locale)
                guard case .photoLabel(let short, _) = scene.kind else {
                    XCTFail("\(item.name)-\(family.name): \(scene.kind)")
                    continue
                }
                XCTAssertNotEqual(short, "5", "\(item.name): a bare year reads as a number of years")
                if item.name == "ja" { XCTAssertTrue(short.contains("令和"), "\(item.name): \(short)") }
                for (sizeName, size) in [("default-text", DynamicTypeSize.large), ("largest-text", .accessibility5)] {
                    let name = "capture-date-\(item.name)-\(family.name)-\(sizeName)"
                    let recorder = AnchorFrameRecorder<OnThisDayWidgetPart>()
                    // Dark, as the Lock Screen draws it, so the exported image shows the light content.
                    let content = OnThisDayWidgetSceneContent(scene: scene)
                        .frame(width: family.size.width, height: family.size.height)
                        .dynamicTypeSize(size)
                        .environment(\.colorScheme, .dark)
                    let stats = try WidgetPixelStats.render(
                        recorder.recording(content, key: OnThisDayWidgetPartFrames.self), size: family.size)
                    try stats.export(named: name, to: WidgetPixelStats.exportDirectory)
                    let bounds = CGRect(origin: .zero, size: family.size)
                    let text = try XCTUnwrap(recorder.frames[.text], name)
                    let symbol = try XCTUnwrap(recorder.frames[.symbol], name)
                    XCTAssertTrue(bounds.insetBy(dx: -0.5, dy: -0.5).contains(text), "\(name): text \(text)")
                    XCTAssertGreaterThan(symbol.width, 4, name)
                    guard family.family == .accessoryRectangular else { continue }
                    // The date is not cut: it is laid out at the full width of one line, which the same content
                    // without a size limit measures. A cut date ("Dec…") is narrower.
                    let ideal = AnchorFrameRecorder<OnThisDayWidgetPart>()
                    _ = try WidgetPixelStats.render(
                        ideal.recording(
                            OnThisDayWidgetSceneContent(scene: scene).fixedSize().dynamicTypeSize(size),
                            key: OnThisDayWidgetPartFrames.self),
                        size: CGSize(width: 800, height: 400))
                    let full = try XCTUnwrap(ideal.frames[.text], name)
                    XCTAssertGreaterThanOrEqual(text.width, full.width - 0.5, "\(name): \(text) of \(full)")
                }
            }
        }
    }

    /// The photo of another day with its date on the Home Screen at the largest accessibility text size: the date
    /// lies inside the widget.
    func testTheDateOfAnotherDaysPhotoFitsTheHomeScreenAtTheLargestTextSize() throws {
        let photo = OnThisDayWidgetPhoto(
            yearsAgo: 3, jpeg: widgetSampleJPEG(), linkToken: "token", captureDay: Self.captureDay)
        let entry = Self.entry(.otherDayPhotos([photo]), photoIndex: 0)
        for (name, family, size) in [
            ("small", WidgetFamily.systemSmall, CGSize(width: 170, height: 170)),
            ("medium", .systemMedium, CGSize(width: 364, height: 170)),
        ] {
            let root = OnThisDayWidgetRoot(entry: entry, family: family, locale: Locale(identifier: "en_US"))
            let recorder = AnchorFrameRecorder<OnThisDayWidgetPart>()
            let stats = try WidgetPixelStats.render(
                recorder.recording(
                    root.composedForTesting.dynamicTypeSize(.accessibility5), key: OnThisDayWidgetPartFrames.self),
                size: size)
            try stats.export(named: "other-day-photo-\(name)-largest-text", to: WidgetPixelStats.exportDirectory)
            let text = try XCTUnwrap(recorder.frames[.text], name)
            XCTAssertTrue(CGRect(origin: .zero, size: size).contains(text), "\(name): text \(text)")
            XCTAssertTrue(stats.isDesignedImage, "\(name): \(stats)")
        }
    }

    /// The widget's text for a library without a photo from an earlier year, in English and German, is not cut: in
    /// the rectangular Lock Screen widget at the default and the largest accessibility text size, and in the small and
    /// medium Home Screen widgets at the default size. The laid-out text is as tall as the whole sentence needs at its
    /// width without a line limit. Each render is exported.
    func testTheWidgetTextForALibraryWithoutEarlierPhotosIsNotCut() throws {
        // The text that the widget shows, in the language of this process, is its own key's text.
        let shownLanguage = L10n.resourceBundle.preferredLocalizations.first ?? "en"
        let shown = OnThisDayWidgetText.message(for: .noEarlierPhotos)
        XCTAssertEqual(shown, Self.catalog(OnThisDayWidgetText.noEarlierPhotosKey, language: shownLanguage))
        var failures: [String] = []
        for language in ["en", "de"] {
            let text =
                language == shownLanguage
                ? shown : Self.catalog(OnThisDayWidgetText.noEarlierPhotosKey, language: language)
            XCTAssertNotEqual(text, OnThisDayWidgetText.noEarlierPhotosKey, "\(language): no catalog entry")
            failures += try Self.cutTexts(text, named: "no-earlier-photos-\(language)").filter { !$0.fits }.map(\.line)
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// `text` as a state's text in the rectangular Lock Screen widget at the default and the largest accessibility
    /// text size and in the small and medium Home Screen widgets at the default size: whether the laid-out text is as
    /// tall as the whole text needs at its width without a line limit. Each render is exported.
    static func cutTexts(_ text: String, named prefix: String) throws -> [(line: String, fits: Bool)] {
        let cases: [(name: String, family: WidgetFamily, size: CGSize, textSize: DynamicTypeSize)] = [
            ("rectangular-default-text", .accessoryRectangular, CGSize(width: 172, height: 76), .large),
            ("rectangular-largest-text", .accessoryRectangular, CGSize(width: 172, height: 76), .accessibility5),
            ("small-default-text", .systemSmall, CGSize(width: 170, height: 170), .large),
            ("medium-default-text", .systemMedium, CGSize(width: 364, height: 170), .large),
        ]
        var results: [(line: String, fits: Bool)] = []
        for item in cases {
            let name = "\(prefix)-\(item.name)"
            let isAccessory = item.family == .accessoryRectangular
            let scene = OnThisDayWidgetScene(family: item.family, kind: .message(text))
            let recorder = AnchorFrameRecorder<OnThisDayWidgetPart>()
            let content = ZStack {
                OnThisDayWidgetBackdrop(scene: scene)
                OnThisDayWidgetSceneContent(scene: scene).padding(
                    isAccessory ? 0 : OnThisDayWidgetRoot.testContentMargin)
            }
            .frame(width: item.size.width, height: item.size.height)
            .dynamicTypeSize(item.textSize)
            .environment(\.colorScheme, .dark)
            let stats = try WidgetPixelStats.render(
                recorder.recording(content, key: OnThisDayWidgetPartFrames.self), size: item.size)
            try stats.export(named: name, to: WidgetPixelStats.exportDirectory)
            guard let laidOut = recorder.frames[.text] else {
                results.append(("\(name): no text frame", false))
                continue
            }
            let font =
                isAccessory ? OnThisDayWidgetSceneContent.accessoryFont : OnThisDayWidgetSceneContent.messageFont
            let limit = isAccessory ? OnThisDayWidgetSceneContent.accessoryTextSizeLimit : .accessibility5
            let whole = AnchorFrameRecorder<OnThisDayWidgetPart>()
            let sentence = Text(text).font(font)
                .fixedSize(horizontal: false, vertical: true)
                .anchorPreference(key: OnThisDayWidgetPartFrames.self, value: .bounds) { [.text: $0] }
                .frame(width: laidOut.width, alignment: .leading)
                .dynamicTypeSize(...limit)
                .dynamicTypeSize(item.textSize)
            _ = try WidgetPixelStats.render(
                whole.recording(sentence, key: OnThisDayWidgetPartFrames.self), size: CGSize(width: 800, height: 800))
            guard let needed = whole.frames[.text] else {
                results.append(("\(name): no measured text", false))
                continue
            }
            let fits = laidOut.height >= needed.height - 0.5
            results.append(("\(name): laid out \(laidOut.height) of \(needed.height) \(fits ? "fits" : "CUT")", fits))
        }
        return results
    }

    /// The text of `key` in `language` from the package String Catalog.
    static func catalog(_ key: String, language: String) -> String {
        guard let path = L10n.resourceBundle.path(forResource: language, ofType: "lproj"),
            let bundle = Bundle(path: path)
        else { return key }
        return bundle.localizedString(forKey: key, value: nil, table: nil)
    }

    func testPrivacyRedactionHidesTheInlineMemoryCountAndKeepsTheSymbol() throws {
        let photo = OnThisDayWidgetPhoto(yearsAgo: 3, jpeg: nil, photoCount: 4)
        let entry = Self.entry(.photos([photo]), photoIndex: 0)
        let size = CGSize(width: 240, height: 40)
        let content = OnThisDayWidgetSceneContent(
            scene: OnThisDayWidgetScene(entry: entry, family: .accessoryInline)
        )
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, .dark)
        let recorder = AnchorFrameRecorder<OnThisDayWidgetPart>()
        let plain = try WidgetPixelStats.render(
            recorder.recording(content, key: OnThisDayWidgetPartFrames.self), size: size)
        let redacted = try WidgetPixelStats.render(content.redacted(reason: .privacy), size: size)
        XCTAssertGreaterThan(plain.differingShare(from: redacted), 0, "The private memory line is redacted")

        let symbol = try XCTUnwrap(recorder.frames[.symbol]).integral
        let plainSymbol = try WidgetPixelStats.render(content, size: size, region: symbol)
        let redactedSymbol = try WidgetPixelStats.render(content.redacted(reason: .privacy), size: size, region: symbol)
        XCTAssertGreaterThan(plainSymbol.drawnShare, 0)
        XCTAssertEqual(plainSymbol.differingShare(from: redactedSymbol), 0, "The calendar stays visible")
    }

    /// Preparing and locked show the symbol and the title, and the symbol alone in the circular family: the
    /// placeholder redaction changes no pixel of them, and neither of the symbol of a circular state's text.
    func testThePlaceholderRedactionKeepsTheSymbolAndTheTitle() throws {
        for state in Self.states
        where ["preparing", "locked", "openApp", "noMemories", "noEarlierPhotos", "off"].contains(state.name) {
            for family in Self.families {
                let isTitle = ["preparing", "locked"].contains(state.name)
                guard isTitle || family.family == .accessoryCircular else { continue }
                let content = OnThisDayWidgetSceneContent(
                    scene: OnThisDayWidgetScene(entry: state.entry, family: family.family))
                let plain = try WidgetPixelStats.render(content, size: family.size)
                let redacted = try WidgetPixelStats.render(content.redacted(reason: .placeholder), size: family.size)
                XCTAssertGreaterThanOrEqual(plain.drawnShare, 0.03, "\(state.name)-\(family.name): \(plain)")
                XCTAssertEqual(
                    plain.differingShare(from: redacted), 0,
                    "\(state.name)-\(family.name): the redaction changed pixels")
            }
        }
    }
}
