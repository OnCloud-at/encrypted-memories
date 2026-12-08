import PhotosCore
import XCTest

@testable import PrivacyFeature

final class AppLockCopyTests: XCTestCase {
    func testUnsupportedLanguagesUseEnglishDurationUnits() {
        let formatter = Duration.UnitsFormatStyle(
            allowedUnits: [.minutes, .seconds], width: .wide, maximumUnitCount: 1)
        XCTAssertEqual(
            formatter.locale(AppLockCopy.durationLocale(preferredLanguages: ["fr"])).format(.seconds(30)), "30 seconds")
        XCTAssertEqual(
            formatter.locale(AppLockCopy.durationLocale(preferredLanguages: ["de"])).format(.seconds(30)), "30 Sekunden"
        )
        XCTAssertEqual(
            formatter.locale(AppLockCopy.durationLocale(preferredLanguages: ["fr", "de"])).format(.seconds(30)),
            "30 Sekunden")
    }
}
