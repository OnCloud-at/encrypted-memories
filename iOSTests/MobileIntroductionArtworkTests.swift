import XCTest
import os

@testable import EncryptedMemoriesMobile

final class MobileIntroductionArtworkTests: XCTestCase {
    @MainActor func testTileAndBackgroundBothAppearWhenThePhotoIsAvailableOnlyOnce() async throws {
        let photo = OSAllocatedUnfairLock(initialState: try XCTUnwrap(IntroductionPhotos.photoData("beach")) as Data?)
        let photos = await IntroductionPhotos.load(["beach", "beach"], ambient: "beach", pixels: 640) { _ in
            photo.withLock { data in
                defer { data = nil }
                return data
            }
        }
        XCTAssertNotNil(photos.tiles["beach"])
        XCTAssertNotNil(photos.ground)
    }
}
