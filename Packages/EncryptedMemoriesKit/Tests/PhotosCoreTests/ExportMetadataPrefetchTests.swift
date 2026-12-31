import Foundation
import SQLiteTestSupport
import Testing

@testable import PhotosCore

@Suite struct ExportMetadataPrefetchTests {
    @Test func fewerOriginalsThanTheReadAheadAreAllRead() async {
        let items = Self.items(2)
        let provider = RecordingMetadataProvider()
        let prefetch = ExportMetadataPrefetch()
        await prefetch.read(items, from: provider) { _, _ in }
        #expect(await prefetch.metadata(at: 0)?.filename == "0")
        #expect(await prefetch.metadata(at: 1)?.filename == "1")
    }

    @Test func aFailedReadDeliversNoMetadata() async {
        let items = Self.items(4)
        let provider = RecordingMetadataProvider(failing: [items[1].uid])
        let prefetch = ExportMetadataPrefetch()
        await prefetch.read(items, from: provider) { _, _ in }
        #expect(await prefetch.metadata(at: 0) != nil)
        #expect(await prefetch.metadata(at: 1) == nil)
        #expect(await prefetch.metadata(at: 2)?.filename == "2")
        #expect(await prefetch.metadata(at: 3)?.filename == "3")
        #expect(provider.pages == [items.dropFirst().map(\.uid)])
        #expect(Set(provider.reads) == Set([items[0].uid, items[1].uid, items[3].uid]))
    }

    @Test func aHeldPageDoesNotBlockTheFirstNameAndEndsWithTheExport() async throws {
        let items = Self.items(4)
        let provider = RecordingMetadataProvider(hold: AsyncTestSignal())
        let prefetch = ExportMetadataPrefetch()
        let read = Task { await prefetch.read(items, from: provider) { _, _ in } }
        defer {
            read.cancel()
            provider.hold?.fire()
        }
        try #require(await provider.started.wait(limit: AsyncTestSignal.hangLimit))
        #expect(await prefetch.metadata(at: 0)?.filename == "0")
        read.cancel()
        await read.value
        #expect(provider.left.hasFired)
        #expect(await prefetch.metadata(at: 1) == nil)
        #expect(provider.reads == [items[0].uid])
    }

    private static func items(_ count: Int) -> [PhotoItem] {
        (0..<count).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "volume", nodeID: "\($0)"), captureTime: Date(timeIntervalSince1970: 0),
                mediaType: "image/jpeg")
        }
    }
}

/// Answers every metadata read with the node identifier as filename, records the reads and the highest index that
/// started, and fails for the given photos.
private final class RecordingMetadataProvider: PhotoMetadataPageProvider, @unchecked Sendable {
    struct Failure: Error {}

    private let lock = NSLock()
    private let failing: Set<PhotoUID>
    private var recorded: [PhotoUID] = []
    private var batches: [[PhotoUID]] = []

    let hold: AsyncTestSignal?
    let started = AsyncTestSignal()
    let left = AsyncTestSignal()

    init(failing: Set<PhotoUID> = [], hold: AsyncTestSignal? = nil) {
        self.hold = hold
        self.failing = failing
    }

    var reads: [PhotoUID] { lock.withLock { recorded } }

    var pages: [[PhotoUID]] { lock.withLock { batches } }

    func metadataPage(for uids: [PhotoUID]) async throws -> PhotoMetadataPage {
        lock.withLock { batches.append(uids) }
        started.fire()
        defer { left.fire() }
        await hold?.wait()
        try Task.checkCancellation()
        let values = uids.dropLast().map { failing.contains($0) ? nil : PhotoMetadata(filename: $0.nodeID) }
        return (values[...], { true })
    }

    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
        lock.withLock { recorded.append(uid) }
        guard !failing.contains(uid) else { throw Failure() }
        return PhotoMetadata(filename: uid.nodeID, fileSize: 1_000)
    }
}
