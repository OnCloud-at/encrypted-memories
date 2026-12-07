import Foundation
import XCTest

@testable import UploadCore

/// The speed estimator under an injected clock: every timestamp comes from the test.
final class BackupUploadSpeedEstimatorTests: XCTestCase {
    private let megabyte: Int64 = 1_000_000

    private func at(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSinceReferenceDate: seconds)
    }

    /// One megabyte per second: a baseline at 0 s, then one megabyte every second up to `end`.
    private func steady(until end: Int, rate: Int64 = 1_000_000) -> BackupUploadSpeedEstimator {
        var estimator = BackupUploadSpeedEstimator()
        estimator.record(bytes: 0, at: at(0))
        for second in 1...end {
            estimator.record(bytes: Int64(second) * rate, at: at(TimeInterval(second)))
        }
        return estimator
    }

    func testNoSpeedBeforeAnyMovement() {
        var estimator = BackupUploadSpeedEstimator()
        XCTAssertNil(estimator.speed(at: at(0)))
        estimator.record(bytes: 5 * megabyte, at: at(0))
        XCTAssertNil(estimator.speed(at: at(10)), "a baseline alone is not a speed")
    }

    func testResetForgetsEverythingAndTheNextSampleIsOnlyABaseline() {
        var estimator = steady(until: 10)
        XCTAssertNotNil(estimator.speed(at: at(10)))
        estimator.reset()
        XCTAssertNil(estimator.speed(at: at(10)))
        estimator.record(bytes: 50 * megabyte, at: at(11))
        estimator.record(bytes: 51 * megabyte, at: at(12))
        XCTAssertNil(estimator.speed(at: at(12)), "a resume starts fresh and warms up again")
    }

    func testCounterThatMovesBackwardIsANewRunner() {
        var estimator = steady(until: 10)
        XCTAssertNotNil(estimator.speed(at: at(10)))
        estimator.record(bytes: 100, at: at(11))
        XCTAssertNil(estimator.speed(at: at(11)))
    }
}
