import XCTest

@testable import GridCore

@MainActor
final class GridProxyContentReadyTests: XCTestCase {
    func testLatestContentReadinessIsReplayedAfterHandlerInstallation() {
        let proxy = GridProxy<String>()
        var revisions: [UInt64] = []

        proxy.reportContentReady(revision: 4)
        proxy.reportContentReady(revision: 7)
        proxy.onContentReady = { revisions.append($0) }

        XCTAssertEqual(revisions, [7])
        proxy.reportContentReady(revision: 9)
        XCTAssertEqual(revisions, [7, 9])
    }
}
