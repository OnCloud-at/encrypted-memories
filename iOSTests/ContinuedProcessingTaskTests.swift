import BackgroundTasks
import Foundation
import Testing

@testable import EncryptedMemoriesMobile

@MainActor @Suite struct ContinuedProcessingTaskTests {
    @Test func theIdentifiersMatchTheDeclaredWildcard() throws {
        let declared = try #require(
            Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
        #expect(declared.contains(PhotoBackupContinuedTask.identifierPrefix + "*"))
        #expect(declared.contains(ContinuedProcessingTask.duplicatesMergePrefix + "*"))
    }
}
