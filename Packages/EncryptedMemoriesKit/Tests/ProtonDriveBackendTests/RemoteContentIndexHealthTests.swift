import Testing
import UploadCore

struct RemoteContentIndexHealthTests {
    @Test func warningThresholdIsBoundedAndPercentageBased() {
        #expect(UploadRemoteContentIndexHealth.degraded(indexedCount: 989, unresolvedCount: 11).shouldWarn)
        #expect(!UploadRemoteContentIndexHealth.degraded(indexedCount: 991, unresolvedCount: 9).shouldWarn)
        #expect(
            UploadRemoteContentIndexHealth.degraded(indexedCount: 19_900, unresolvedCount: 100).warningThreshold == 100)
    }
}
