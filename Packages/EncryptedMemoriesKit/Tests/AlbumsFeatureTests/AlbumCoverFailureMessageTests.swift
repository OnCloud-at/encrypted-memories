import Foundation
import PhotosCore
import XCTest

@testable import AlbumCore
@testable import AlbumsFeature

final class AlbumCoverFailureMessageTests: XCTestCase {
    private let generic = "generic cover text"

    private func message(for error: any Error) -> String? {
        AlbumFailurePresentation.coverMessage(for: error) { text in
            text == .albumCover ? generic : "unexpected \(text)"
        }
    }

    func testCancellationShowsNoAlert() {
        XCTAssertNil(message(for: CancellationError()))
        XCTAssertNil(message(for: URLError(.cancelled)))
        XCTAssertNil(message(for: AlbumError.requestFailed(AlbumWriteCause(CancellationError()))))
    }
}
