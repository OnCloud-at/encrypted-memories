import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend

struct RecentDecryptedBlocksTests {
    /// A player that waits for one block must not wait for another block that read-ahead decrypts, and a block that is
    /// still in use must not leave, or it is decrypted again.
    @Test func eachBlockDecryptsOnceAndNeverWaitsForAnother() async throws {
        let blocks = RecentDecryptedBlocks(runtimeState: LibraryRuntimeState())
        let held = DispatchSemaphore(value: 0)
        let (started, start) = AsyncStream<Void>.makeStream()
        let first = Task {
            try await blocks.block(1) {
                start.finish()
                held.wait()
                return Data([1])
            }
        }
        for await _ in started {}
        for index in 2...RecentDecryptedBlocks.limit {
            #expect(try await blocks.block(index) { Data([2]) } == Data([2]))
        }
        held.signal()
        #expect(try await blocks.block(1) { Data([9]) } == Data([1]))
        #expect(try await first.value == Data([1]))

        _ = try await blocks.block(100) { Data() }
        #expect(blocks.contains(1))
        #expect(!blocks.contains(2))
    }
}
