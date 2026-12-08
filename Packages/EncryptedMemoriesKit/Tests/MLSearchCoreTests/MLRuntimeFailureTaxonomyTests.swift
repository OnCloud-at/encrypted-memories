import Foundation
import Testing

@testable import MLSearchCore

@Suite struct MLRuntimeFailureTaxonomyTests {
    @Test func typedDispositionDoesNotNeedPersistence() {
        let failure = MLRuntimeFailure(
            category: .unknown,
            debugDescription: "unclassified runtime error"
        )
        #expect(failure.category == .unknown)
        #expect(failure.disposition == .unknown)
        #expect(failure.isRetryable)
    }
}
