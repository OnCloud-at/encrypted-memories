import Foundation
import XCTest

@testable import PhotosCore

private final class SeededQueueSupportSource: BackupQueueSupportSource {
    let total: Int
    init(total: Int) { self.total = total }
    func backupSupportSnapshot() -> BackupQueueSupportSnapshot {
        var result = BackupQueueSupportSnapshot()
        result.isAvailable = true
        result.total = total
        return result
    }
}

final class SupportDiagnosticsSectionsTests: XCTestCase {
    func testSourcesDeduplicateStoresAndDoNotRetainTheirOwners() {
        let sources = SupportDiagnosticsSources()
        let first = SeededQueueSupportSource(total: 1)
        sources.registerQueue(first, key: "same-private-path")
        do {
            let second = SeededQueueSupportSource(total: 2)
            sources.registerQueue(second, key: "same-private-path")
            XCTAssertEqual(sources.queueSnapshots().map(\.total), [2])
            withExtendedLifetime(second) {}
        }
        XCTAssertEqual(sources.queueSnapshots().map(\.total), [1])
        withExtendedLifetime(first) {}
    }

    func testIdentifierHashIsStableWithinReportAndDifferentBetweenReports() {
        let first = SupportReportIdentifierHasher()
        let second = SupportReportIdentifierHasher()
        let identifier = "/private/person/private-photo.jpg"
        XCTAssertEqual(first.hash(identifier), first.hash(identifier))
        XCTAssertNotEqual(first.hash(identifier), second.hash(identifier))
        XCTAssertNotEqual(first.hash(identifier), first.hash("another-photo"))
        XCTAssertEqual(first.hash(identifier).count, 64)
        XCTAssertFalse(first.hash(identifier).contains("private"))
    }
}
