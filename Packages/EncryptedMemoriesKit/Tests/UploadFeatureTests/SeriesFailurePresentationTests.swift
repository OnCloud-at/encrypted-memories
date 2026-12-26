import Foundation
import XCTest

@testable import UploadCore

final class SeriesFailurePresentationTests: XCTestCase {
    func testUnknownFailureHasAnEmptyReasonAndKeepsRetry() {
        let failure = NSError(
            domain: "ExampleSeriesFailure", code: 503,
            userInfo: [NSLocalizedDescriptionKey: "Example service diagnostic"])
        XCTAssertEqual(SeriesFailurePresentation(error: failure).message, "")
        XCTAssertTrue(SeriesFailurePresentation(error: failure).canRetry)
        let denied = UploadError.permissionDenied("photo.jpg")
        let blocked = SeriesFailurePresentation(error: denied)
        XCTAssertFalse(blocked.canRetry)
        XCTAssertEqual(blocked.message, denied.errorDescription)
    }

    func testAMissingLibraryDoesNotOfferRetry() {
        let presentation = SeriesFailurePresentation(error: SeriesDissolutionError.libraryUnavailable)
        XCTAssertFalse(presentation.canRetry)
        XCTAssertEqual(presentation.message, SeriesDissolutionError.libraryUnavailable.errorDescription)
        // The own-library refusal is a different situation, so the two reasons must never read alike.
        XCTAssertNotEqual(presentation.message, SeriesDissolutionError.notOwnLibrary.errorDescription)
    }

    func testOnlyAnUnconfirmedCopyOffersRetryAmongKnownFailures() {
        XCTAssertTrue(SeriesFailurePresentation(error: SeriesDissolutionError.copyNotConfirmed).canRetry)
        for failure in [
            SeriesDissolutionError.invalidSelection, .notOwnLibrary, .alreadyRunning,
            .blockedByForeignDraft("example.jpg"), .trashNotConfirmed,
        ] {
            XCTAssertFalse(SeriesFailurePresentation(error: failure).canRetry, "\(failure)")
        }
    }
}
