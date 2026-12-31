import Foundation
import XCTest

@testable import TimelineCore

/// Locks the production selection table of the touch ladders.
/// Touch-compact intentionally starts at two columns so iPhone never renders a giant single-thumbnail tile.
final class TimelineGridProfileResolverTests: XCTestCase {
    private let resolver = TimelineGridProfileConfiguration.production.resolver

    func testTouchNarrowViewportResolvesTouchCompactProfile() {
        let profile = resolver.profile(
            for: TimelineGridViewport(layoutWidth: 402)
        )
        XCTAssertEqual(profile.id, "touchCompactTimeline")
    }

    func testTouchPortraitTabletStartsAtThreeColumns() throws {
        let profile = resolver.profile(
            for: TimelineGridViewport(layoutWidth: 768)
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
                for: TimelineGridViewport(layoutWidth: width)
            )
            XCTAssertEqual(profile.id, "touchRegularTimeline", "width \(width)")
            XCTAssertEqual(profile.metrics(level: profile.defaultLevel).nominalColumns, 6)
        }
    }
}
