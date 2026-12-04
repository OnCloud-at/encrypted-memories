import OnThisDayWidgetCore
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

    static let states: [(name: String, entry: OnThisDayEntry)] = [
        ("years", entry(.photos([OnThisDayWidgetPhoto(yearsAgo: 3, jpeg: nil)]), photoIndex: 0)),
        ("gallery-sample", .gallerySample),
        ("preparing", entry(.preparing)),
        ("locked", entry(.locked)),
        ("openApp", entry(.openApp)),
        ("noMemories", entry(.noMemories)),
        ("off", entry(.off)),
    ]

    /// The text of every Home Screen state without a photo, at the default and the largest accessibility text size,
    /// in light and dark mode: at least 4.5:1 against the artwork behind it, and never on the calendar mark.
    func testTheTextOnTheArtworkKeepsItsContrastAndStaysOffTheMarkAtEveryTextSize() throws {
        for (name, size) in [("default-text", DynamicTypeSize.large), ("largest-text", .accessibility5)] {
            let result = try OnThisDayWidgetTextCheck.run(textSize: size, named: name)
            XCTAssertEqual(result.lines.count, 36, name)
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

    /// Preparing and locked show the symbol and the title, and the symbol alone in the circular family: the
    /// placeholder redaction changes no pixel of them, and neither of the symbol of a circular state's text.
    func testThePlaceholderRedactionKeepsTheSymbolAndTheTitle() throws {
        for state in Self.states where ["preparing", "locked", "openApp", "noMemories", "off"].contains(state.name) {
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
