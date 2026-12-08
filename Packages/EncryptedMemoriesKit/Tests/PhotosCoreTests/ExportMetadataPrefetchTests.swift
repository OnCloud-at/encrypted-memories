import Foundation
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
        let items = Self.items(3)
        let provider = RecordingMetadataProvider(failing: [items[1].uid])
        let prefetch = ExportMetadataPrefetch()
        await prefetch.read(items, from: provider) { _, _ in }
        #expect(await prefetch.metadata(at: 0) != nil)
        #expect(await prefetch.metadata(at: 1) == nil)
        #expect(await prefetch.metadata(at: 2) != nil)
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
private final class RecordingMetadataProvider: PhotoMetadataProvider, @unchecked Sendable {
    struct Failure: Error {}

    private let lock = NSLock()
    private let failing: Set<PhotoUID>
    private var recorded: [PhotoUID] = []
    private var highest = -1

    init(failing: Set<PhotoUID> = []) {
        self.failing = failing
    }

    var reads: [PhotoUID] { lock.withLock { recorded } }

    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
        lock.withLock {
            recorded.append(uid)
            highest = max(highest, Int(uid.nodeID) ?? -1)
        }
        guard !failing.contains(uid) else { throw Failure() }
        return PhotoMetadata(filename: uid.nodeID, fileSize: 1_000)
    }
}
