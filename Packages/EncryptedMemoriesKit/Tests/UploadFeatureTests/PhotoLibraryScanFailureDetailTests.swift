import UploadCore
import XCTest

@testable import PhotoLibraryBackupAdapter

/// The diagnostics keep one fixed technical wording for a failed scan; the person sees only the localized message.
final class PhotoLibraryScanFailureDetailTests: XCTestCase {
    func testAnotherUploadFailureKeepsNeitherItsTextNorItsFileName() {
        let error = UploadError.fileMissing("private-name.heic")
        let bridged = error as NSError
        let detail = PhotoLibraryBackupController.scanFailureDetail(error)
        XCTAssertEqual(detail, "\(bridged.domain) \(bridged.code)")
        XCTAssertFalse(detail.contains("private-name"), detail)
    }
}
