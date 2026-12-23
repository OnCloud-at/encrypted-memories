import Foundation
import XCTest

@testable import TimelineCore

/// Locks the production grid-profile selection table: pointer surfaces keep the original ladders
/// (macOS spacing must not change), touch surfaces resolve dedicated touch ladders with tighter gaps.
/// Touch-compact intentionally starts at two columns so iPhone never renders a giant single-thumbnail tile.
final class TimelineGridProfileResolverTests: XCTestCase {
    private let resolver = TimelineGridProfileConfiguration.production.resolver

    func testDefaultInputAffinityIsPointer() {
        // Call sites that never mention input (the macOS feature) must keep resolving pointer profiles.
        XCTAssertEqual(TimelineGridViewport(layoutWidth: 900).inputAffinity, .pointer)
    }

    func testTouchNarrowViewportResolvesTouchCompactProfile() {
        let profile = resolver.profile(
            for: TimelineGridViewport(layoutWidth: 402, inputAffinity: .touch)
        )
        XCTAssertEqual(profile.id, "touchCompactTimeline")
    }

    func testTouchPortraitTabletStartsAtThreeColumns() throws {
        let profile = resolver.profile(
            for: TimelineGridViewport(layoutWidth: 768, inputAffinity: .touch)
        )
        XCTAssertEqual(profile.id, "touchCompactTimeline")
        XCTAssertEqual(profile.metrics(level: profile.defaultLevel).nominalColumns, 3)

        let suite = "TimelineGridProfileResolverTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        TimelineGridLevelPreference.save(3, profileID: profile.id, in: defaults)
        XCTAssertEqual(TimelineGridLevelPreference.level(for: profile, in: defaults), 3)
        TimelineGridLevelPreference.save(profile.levels.count, profileID: profile.id, in: defaults)
        XCTAssertEqual(
            TimelineGridLevelPreference.level(for: profile, in: defaults), profile.defaultLevel,
            "a stored level outside the ladder falls back to the default")
    }

    func testTouchWideViewportResolvesTouchRegularProfile() {
        for width: CGFloat in [821, 1210] {
            let profile = resolver.profile(
                for: TimelineGridViewport(layoutWidth: width, inputAffinity: .touch)
            )
            XCTAssertEqual(profile.id, "touchRegularTimeline", "width \(width)")
            XCTAssertEqual(profile.metrics(level: profile.defaultLevel).nominalColumns, 6)
        }
    }

    func testUnknownInputAffinityStringIsRejected() {
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>defaultProfileID</key><string>p</string>
            <key>selectionRules</key><array><dict>
            <key>profileID</key><string>p</string>
            <key>inputAffinity</key><string>stylus</string>
            </dict></array>
            <key>profiles</key><array><dict>
            <key>id</key><string>p</string>
            <key>defaultLevel</key><integer>0</integer>
            <key>levels</key><array><dict>
            <key>id</key><integer>0</integer>
            <key>nominalColumns</key><integer>3</integer>
            <key>gap</key><real>2</real>
            <key>monthLabels</key><false/>
            <key>supportedContentModes</key><array><string>squareFillCrop</string></array>
            <key>defaultContentMode</key><string>squareFillCrop</string>
            </dict></array>
            </dict></array>
            </dict></plist>
            """
        XCTAssertThrowsError(try TimelineGridProfileConfiguration.load(data: Data(plist.utf8))) { error in
            guard case TimelineGridProfileConfigurationError.invalidSelectionInputAffinity = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }
}
