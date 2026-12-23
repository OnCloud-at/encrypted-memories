import XCTest

@testable import PhotosCore

final class DiskCacheBudgetPolicyTests: XCTestCase {
    func testOpenedMediaLimitIsATenthOfFreeAndCachedSpaceWithinFloorAndCeiling() {
        let gib: Int64 = 1 << 30
        let mib: Int64 = 1 << 20
        func limit(_ free: Int64, _ cache: Int64) -> Int64 {
            DiskCacheBudgetPolicy.openedMediaLimit(availableBytes: free, cacheBytes: cache)
        }
        XCTAssertEqual(limit(30 * gib, 10 * gib), 4 * gib)
        XCTAssertEqual(limit(0, 0), 512 * mib)
        XCTAssertEqual(limit(-gib, -gib), 512 * mib)
        XCTAssertEqual(limit(2_000 * gib, 0), 50 * gib)
        XCTAssertEqual(limit(Int64.max, Int64.max), 50 * gib)
    }
}
