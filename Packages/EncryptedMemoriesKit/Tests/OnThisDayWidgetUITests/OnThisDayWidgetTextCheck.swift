import OnThisDayWidgetCore
import SwiftUI
import WidgetKit

#if SWIFT_PACKAGE
    @testable import OnThisDayWidgetUI
#endif

/// The text of a widget state on the artwork, measured in one family, appearance and text size: the contrast of white
/// text against the lightest pixel of the artwork behind the text's frame, and whether that frame overlaps the
/// calendar mark. The package render tests (macOS, which has no Dynamic Type) and the iOS app tests (the largest
/// accessibility text size) share this file.
@MainActor
enum OnThisDayWidgetTextCheck {
    /// The WCAG minimum for normal text.
    static let minimumContrast = 4.5

    /// The states whose content is a text on the artwork: a hint, or the title.
    static let states: [(name: String, entry: OnThisDayEntry)] = [
        ("photo-undecodable", entry(.photos([OnThisDayWidgetPhoto(yearsAgo: 3, jpeg: Data([0xFF, 0xD8]))]), 0)),
        ("preparing", entry(.preparing)),
        ("locked", entry(.locked)),
        ("openApp", entry(.openApp)),
        ("noMemories", entry(.noMemories)),
        ("noEarlierPhotos", entry(.noEarlierPhotos)),
        ("off", entry(.off)),
    ]

    static let families: [(name: String, family: WidgetFamily, size: CGSize)] = [
        ("small", .systemSmall, CGSize(width: 170, height: 170)),
        ("medium", .systemMedium, CGSize(width: 364, height: 170)),
        ("large", .systemLarge, CGSize(width: 364, height: 382)),
    ]

    static let schemes: [(name: String, scheme: ColorScheme)] = [("light", .light), ("dark", .dark)]

    private static func entry(_ content: OnThisDayWidgetContent, _ photoIndex: Int? = nil) -> OnThisDayEntry {
        OnThisDayEntry(date: .now, content: content, photoIndex: photoIndex)
    }

    /// One line per render, and the lines of the renders that fail.
    typealias Result = (lines: [String], failures: [String])

    /// Checks every state, family and appearance at `textSize`.
    static func run(textSize: DynamicTypeSize, named textSizeName: String) throws -> Result {
        var lines: [String] = []
        var failures: [String] = []
        for state in states {
            for family in families {
                for scheme in schemes {
                    let name = "\(state.name)-\(family.name)-\(scheme.name)-\(textSizeName)"
                    let root = OnThisDayWidgetRoot(entry: state.entry, family: family.family)
                    let recorder = AnchorFrameRecorder<OnThisDayWidgetPart>()
                    let composed = recorder.recording(root.composedForTesting, key: OnThisDayWidgetPartFrames.self)
                        .environment(\.colorScheme, scheme.scheme)
                        .dynamicTypeSize(textSize)
                    let stats = try WidgetPixelStats.render(composed, size: family.size)
                    try stats.export(named: name, to: WidgetPixelStats.exportDirectory)
                    let backdrop = try WidgetRawPixels.render(
                        OnThisDayWidgetBackdrop(scene: root.scene).environment(\.colorScheme, scheme.scheme),
                        size: family.size)
                    guard let text = recorder.frames[.text], let contrast = backdrop.worstContrastOfWhite(in: text)
                    else {
                        failures.append("\(name): no text frame")
                        continue
                    }
                    let mark = recorder.frames[.mark] ?? .zero
                    let overlap = text.intersection(mark)
                    let overlaps = !overlap.isNull && overlap.width > 0.5 && overlap.height > 0.5
                    let line = "\(name): contrast=\(String(format: "%.2f", contrast)) text=\(text) mark=\(mark)"
                    lines.append(line)
                    if contrast < minimumContrast || overlaps { failures.append(line) }
                }
            }
        }
        return (lines, failures)
    }
}
