import SQLiteTestSupport
import XCTest

extension XCTestCase {
    /// The limit only ends a hung test. Machine load never reaches it.
    static var hangLimit: Duration { AsyncTestSignal.hangLimit }

    func awaitEvent(
        _ signal: AsyncTestSignal, _ description: String, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let happened = await signal.wait(limit: Self.hangLimit)
        XCTAssertTrue(happened, "\(description) did not happen", file: file, line: line)
    }
}
