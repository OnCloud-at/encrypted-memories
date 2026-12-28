import Testing

@testable import DesignSystemCore

@Suite struct TipJarProductAvailabilityTests {
    @Test func keepsAvailableProductsInConfiguredOrder() {
        let expected = ["small", "medium", "large", "extra_large"]
        let ordered = TipJarProductAvailability.orderedAvailableIdentifiers(
            expected: expected,
            returned: ["extra_large", "large", "medium"]
        )

        #expect(ordered == ["medium", "large", "extra_large"])
        #expect(TipJarProductAvailability.orderedAvailableIdentifiers(expected: expected, returned: []).isEmpty)
    }
}
