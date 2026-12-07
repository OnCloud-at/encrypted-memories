import BackgroundTasks
import Foundation
import Testing

@testable import EncryptedMemoriesMobile

@MainActor @Suite struct MobileContinuedBackupTaskTests {
    @Test func theIdentifiersMatchTheDeclaredWildcard() throws {
        let declared = try #require(
            Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
        #expect(declared.contains(PhotoBackupContinuedTask.identifierPrefix + "*"))
    }
}
