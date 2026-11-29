import Foundation
import XCTest

@testable import EncryptedMemoriesMobile

#if DEBUG
    /// The UI tests fix the day of On This Day with `-EncryptedMemoriesFixtureToday YYYY-MM-DD`. Only a valid day is
    /// accepted; anything else must never fall back to the real date.
    final class MobileFixtureTodayTests: XCTestCase {
        private var calendar: Calendar {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
            return calendar
        }

        func testAValidDayIsNoonOfThatDay() throws {
            let day = try XCTUnwrap(MobileUITestLaunch.fixtureDay("2026-11-28", calendar: calendar))
            let parts = calendar.dateComponents([.year, .month, .day, .hour], from: day)
            XCTAssertEqual(parts, DateComponents(year: 2026, month: 11, day: 28, hour: 12))
        }

        func testMalformedOrImpossibleDaysAreRejected() {
            for text in ["2026-11", "2026-13-45", "2026-02-30", "26-11-28", "2026-1-28", "2026-11-28-1", "today", ""] {
                XCTAssertNil(MobileUITestLaunch.fixtureDay(text, calendar: calendar), text)
            }
            XCTAssertNotNil(MobileUITestLaunch.fixtureDay("2028-02-29", calendar: calendar), "a leap day is a day")
        }

        func testWithoutTheArgumentThereIsNoFixedDay() {
            XCTAssertNil(MobileUITestLaunch.fixtureToday(arguments: ["-EncryptedMemoriesUITestFixture"]))
        }
    }
#endif
