import XCTest

@testable import PhotosCore

final class SharedFailureMappingTests: XCTestCase {
    func testOnlyAProvenConnectionBreakClassifiesAnInterruptedPlayerAsOffline() {
        func playerFailure(_ underlying: URLError.Code) -> NSError {
            NSError(
                domain: "AVFoundationErrorDomain", code: -11800,
                userInfo: [NSUnderlyingErrorKey: URLError(underlying)])
        }
        XCTAssertEqual(
            VideoPlaybackError.classifyPlaybackFailure(playerFailure(.networkConnectionLost)), .networkUnavailable)
        XCTAssertEqual(
            VideoPlaybackError.classify(playerFailure(.networkConnectionLost)), .playerItemFailed(detail: "AV-11800"))
        for refusal in [URLError.Code.serverCertificateUntrusted, .userAuthenticationRequired, .timedOut] {
            XCTAssertEqual(
                VideoPlaybackError.classifyPlaybackFailure(playerFailure(refusal)),
                .playerItemFailed(detail: "AV-11800"))
        }
        XCTAssertEqual(
            VideoPlaybackError.classifyPlaybackFailure(NSError(domain: "AVFoundationErrorDomain", code: -11800)),
            .playerItemFailed(detail: "AV-11800"))
    }

    func testVideoAndExportCauses() {
        XCTAssertNil(VideoPlaybackError.timedOut.userMessage)
        XCTAssertEqual(VideoPlaybackError.authExpired.userMessage, L10n.string("auth.sign_in_again"))
        XCTAssertEqual(VideoPlaybackError.networkUnavailable.failureCause, .network)
        XCTAssertEqual(VideoPlaybackError.authExpired.failureCause, .authentication)
        XCTAssertEqual(VideoPlaybackError.streamURLUnavailable.failureCause, .unsupported)
        XCTAssertEqual(VideoPlaybackError.quotaOrRateLimited.failureCause, .rateLimited)
        XCTAssertEqual(VideoPlaybackError.unsupportedCodec.failureCause, .permanent)
        XCTAssertEqual(VideoPlaybackError.metadataUnavailable.failureCause, .unknown)
        XCTAssertEqual(VideoPlaybackError.timedOut.failureCause, .unknown)
        XCTAssertEqual(VideoPlaybackError.localFileError.failureCause, .unknown)
        XCTAssertEqual(VideoPlaybackError.notVideo.failureCause, .permanent)
        XCTAssertEqual(VideoPlaybackError.decryptionFailed.failureCause, .permanent)
        XCTAssertEqual(VideoPlaybackError.malformedContent.failureCause, .permanent)
        XCTAssertEqual(OriginalExportWriter.Failure.lowDisk.failureCause, .deviceStorage)
        XCTAssertEqual(DragOutStagingFailure.cancelled.failureCause, .cancelled)
        XCTAssertEqual(
            DragOutStagingFailure.diskSpaceInsufficient(required: 2, available: 1).failureCause, .deviceStorage)
        XCTAssertEqual(DragOutStagingFailure.writeFailed("x").failureCause, .unknown)
        XCTAssertEqual(VideoPlaybackError.rangeNotSupported.failureCause, .unknown)
        XCTAssertEqual(VideoPlaybackError.playerItemFailed(detail: nil).failureCause, .unknown)
        XCTAssertEqual(VideoPlaybackError.unknown(detail: "fixture").failureCause, .unknown)
    }
    func testPartialFavoriteMutationRequiresReconciliation() {
        let uid = PhotoUID(volumeID: "v", nodeID: "n")
        let error = FavoriteMutationError(succeeded: [uid], failed: [], diagnosticMessage: "")
        XCTAssertEqual(error.failureCause, .partialCompletion)
        let unconfirmed = FavoriteMutationError(succeeded: [], failed: [uid], diagnosticMessage: "")
        XCTAssertEqual(unconfirmed.failureCause, .unknown)
    }
}
