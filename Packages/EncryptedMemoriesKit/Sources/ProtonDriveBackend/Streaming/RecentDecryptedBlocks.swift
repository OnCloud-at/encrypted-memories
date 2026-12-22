import Foundation
import PhotosCore

/// The most recently used decrypted blocks of a video, about 4 MB each. The player reads several places of a
/// high-bitrate file in turn, so the least recent block leaves first and a block is decrypted once for all readers.
final class RecentDecryptedBlocks: @unchecked Sendable {
    static let limit = 48

    private let lock = NSLock()
    /// Least recent first. A running decrypt is an entry too, so a second reader waits for it.
    private var blocks: [(index: Int, clear: Task<Data, Error>, isRunning: Bool)] = []
    private var isClosed = false
    private var tier: MemoryBudgetTier
    private var tierUpdates: Task<Void, Never>?

    init(runtimeState: LibraryRuntimeState = .shared) {
        tier = runtimeState.snapshot().memoryBudgetTier
        let updates = runtimeState.updates()
        tierUpdates = Task { [weak self] in
            for await snapshot in updates { self?.use(snapshot.memoryBudgetTier) }
        }
    }

    deinit { tierUpdates?.cancel() }

    /// The block in use and its neighbours stay even under memory pressure.
    var capacity: Int { lock.withLock { capacityLocked } }
    private var capacityLocked: Int { max(4, Int(Double(Self.limit) * tier.budgetScale)) }

    func contains(_ index: Int) -> Bool { lock.withLock { blocks.contains { $0.index == index } } }

    func recent(_ index: Int) async throws -> Data? { try await lock.withLock { recentLocked(index) }?.value }

    /// Decrypts outside the lock, so different blocks decrypt at the same time.
    func block(_ index: Int, decrypt: @escaping @Sendable () throws -> Data) async throws -> Data {
        let clear = lock.withLock { () -> Task<Data, Error> in
            if let shared = recentLocked(index) { return shared }
            let started = Task {
                // The player can close while this task waits for a thread. Then the key is not used any more.
                guard !lock.withLock({ isClosed }) else { throw CancellationError() }
                return try decrypt()
            }
            blocks.append((index, started, true))
            trimLocked()
            return started
        }
        let result = await clear.result
        lock.withLock {
            if case .failure = result { blocks.removeAll { $0.clear == clear } }
            if let position = blocks.firstIndex(where: { $0.clear == clear }) { blocks[position].isRunning = false }
            trimLocked()
        }
        return try result.get()
    }

    /// Removes every block. A decrypt that starts later is refused, so no clear content stays behind.
    func close() {
        lock.withLock {
            isClosed = true
            blocks.removeAll()
        }
    }

    private func use(_ newTier: MemoryBudgetTier) {
        lock.withLock {
            tier = newTier
            trimLocked()
        }
    }

    private func recentLocked(_ index: Int) -> Task<Data, Error>? {
        guard let position = blocks.firstIndex(where: { $0.index == index }) else { return nil }
        blocks.append(blocks.remove(at: position))
        return blocks.last?.clear
    }

    /// A running decrypt never leaves, or the next reader starts a second one.
    private func trimLocked() {
        while blocks.count > capacityLocked, let oldest = blocks.firstIndex(where: { !$0.isRunning }) {
            blocks.remove(at: oldest)
        }
    }
}
