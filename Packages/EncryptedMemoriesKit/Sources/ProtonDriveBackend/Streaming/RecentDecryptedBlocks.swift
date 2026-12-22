import Foundation
import PhotosCore

/// The most recently used decrypted blocks of a video, about 4 MB each. The player reads several places of a
/// high-bitrate file in turn, so the least recent block leaves first and a block is decrypted once for all readers.
final class RecentDecryptedBlocks: @unchecked Sendable {
    static let limit = 48

    private let lock = NSLock()
    /// Least recent first. A running decrypt is an entry too, so a second reader waits for it.
    private var blocks: [(index: Int, clear: Task<Data, Error>)] = []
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

    func contains(_ index: Int) -> Bool { lock.withLock { blocks.contains { $0.index == index } } }

    func recent(_ index: Int) async throws -> Data? { try await lock.withLock { recentLocked(index) }?.value }

    /// Decrypts outside the lock, so different blocks decrypt at the same time.
    func block(_ index: Int, decrypt: @escaping @Sendable () throws -> Data) async throws -> Data {
        let clear = lock.withLock { () -> Task<Data, Error> in
            if let running = recentLocked(index) { return running }
            let started = Task { try decrypt() }
            blocks.append((index, started))
            trimLocked()
            return started
        }
        do {
            return try await clear.value
        } catch {
            lock.withLock { blocks.removeAll { $0.clear == clear } }
            throw error
        }
    }

    func removeAll() { lock.withLock { blocks.removeAll() } }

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

    /// The block in use and its neighbours stay even under memory pressure.
    private func trimLocked() {
        let allowed = max(4, Int(Double(Self.limit) * tier.budgetScale))
        blocks.removeFirst(max(0, blocks.count - allowed))
    }
}
