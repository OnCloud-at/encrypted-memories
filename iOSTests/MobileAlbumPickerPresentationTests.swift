import SwiftUI
import XCTest

@testable import EncryptedMemoriesMobile

final class MobileAlbumPickerPresentationTests: XCTestCase {
    /// A compact width opens the picker as a sheet of the screen, and any other width opens the popover of the bar
    /// item. Only the path that is shown reads or clears the request, so the other path never closes it.
    func testEachWidthOpensTheAlbumPickerOnOneSurfaceOnly() {
        for (size, usesSheet) in [(UserInterfaceSizeClass.compact, true), (.regular, false), (nil, false)] {
            var requested = true
            let request = Binding(get: { requested }, set: { requested = $0 })
            let sheet = MobileAlbumPickerPresentation.binding(request, isSheet: true, horizontalSizeClass: size)
            let popover = MobileAlbumPickerPresentation.binding(request, isSheet: false, horizontalSizeClass: size)
            XCTAssertEqual(sheet.wrappedValue, usesSheet, "sheet at \(String(describing: size))")
            XCTAssertEqual(popover.wrappedValue, !usesSheet, "popover at \(String(describing: size))")

            (usesSheet ? popover : sheet).wrappedValue = false
            XCTAssertTrue(requested, "the hidden surface must not close the picker at \(String(describing: size))")
            (usesSheet ? sheet : popover).wrappedValue = false
            XCTAssertFalse(requested, "the shown surface closes the picker at \(String(describing: size))")
        }
    }
}
