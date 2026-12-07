import XCTest

@testable import PhotosCore

final class DiskCacheBudgetPolicyTests: XCTestCase {
    private let gib: Int64 = 1 << 30
    private let mib: Int64 = 1 << 20

    func testMacOriginalsOverrideDistinguishesAbsentBoundedAndUnlimited() {
        let absent = DiskCacheBudgetPolicy(platform: .macOS)
        let bounded = DiskCacheBudgetPolicy(platform: .macOS, originalsOverride: .bounded(3 * gib))
        let unlimited = DiskCacheBudgetPolicy(platform: .macOS, originalsOverride: .unlimited)
        XCTAssertEqual(absent.originalsBudget, .bytes(5 * gib))
        XCTAssertEqual(bounded.originalsBudget, .bytes(3 * gib))
        XCTAssertEqual(unlimited.originalsBudget, .unlimited)
        XCTAssertEqual(
            DiskCacheBudgetPolicy(platform: .macOS, originalsOverride: .bounded(0)).originalsBudget, .bytes(0))
    }

    func testMobileIgnoresMacOnlyOverride() {
        let policy = DiskCacheBudgetPolicy(platform: .mobile, originalsOverride: .unlimited)
        XCTAssertEqual(policy.originalsBudget, .bytes(512 * mib))
    }

    func testExtremeBoundedOverrideDoesNotOverflow() {
        XCTAssertEqual(
            DiskCacheBudgetPolicy(platform: .macOS, originalsOverride: .bounded(Int64.max)).originalsBudget,
            .bytes(Int64.max))
        XCTAssertEqual(
            DiskCacheBudgetPolicy(platform: .macOS, originalsOverride: .bounded(Int64.min)).originalsBudget,
            .bytes(0))
    }
}
