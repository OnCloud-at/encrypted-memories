import PhotosCore
import XCTest

@testable import PrivacyFeature

final class WidgetConsentCopyTests: XCTestCase {
    /// The footer always says that the widget copies are stored outside the end-to-end encryption of the library; while
    /// App Lock is on, it also says that the widget keeps showing its photos.
    func testTheAppLockWarningShowsOnlyWhileAppLockIsOn() {
        let stored = L10n.string("settings.privacy_widgets_footer")
        let warning = L10n.string("settings.privacy_widgets_app_lock")
        XCTAssertEqual(WidgetConsentCopy.footer(appLockEnabled: false), [stored])
        XCTAssertEqual(WidgetConsentCopy.footer(appLockEnabled: true), [stored, warning])
        XCTAssertNotEqual(stored, "settings.privacy_widgets_footer", "the catalog holds the text")
        XCTAssertNotEqual(warning, "settings.privacy_widgets_app_lock", "the catalog holds the text")
    }
}
