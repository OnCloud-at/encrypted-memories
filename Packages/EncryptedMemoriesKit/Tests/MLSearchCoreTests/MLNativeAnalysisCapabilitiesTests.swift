import Foundation
import Testing

@testable import MLSearchCore

@Suite struct MLNativeAnalysisCapabilitiesTests {
    @Test func nativeCapabilityAloneDoesNotExposeSearchScope() {
        let snapshot = MLNativeAnalysisCapabilitySnapshot(
            providerIdentifier: "apple.vision",
            sdkIdentifier: "iphoneos26.5",
            capabilities: [
                MLNativeAnalysisCapability(
                    kind: .textRecognition,
                    implementationIdentifier: "apple.vision.recognize-text",
                    availability: .available,
                    selectedRevision: "revision3",
                    supportedRevisions: ["revision3"]
                )
            ]
        )

        #expect(snapshot.availableKinds.contains(.textRecognition))
        #expect(MLSearchScopePolicy.availableScopes(for: [.semantic]) == [.all])
    }
}

extension MLNativeAnalysisCapabilitySnapshot {
    var availableKinds: [MLNativeAnalysisKind] {
        capabilities.compactMap { $0.isAvailable ? $0.kind : nil }
    }
}
