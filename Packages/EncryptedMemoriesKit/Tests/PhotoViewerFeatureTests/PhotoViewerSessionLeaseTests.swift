import CryptoKit
import Foundation
import MediaByteCache
import MediaCache
import PhotosCore
import XCTest

@testable import PhotoViewerFeature

/// The viewer must stop all work for a photo once the account of one of its caches changed. The lease of every cache
/// the viewer holds is checked; a cache that the viewer does not hold imposes nothing.
@MainActor
final class PhotoViewerSessionLeaseTests: XCTestCase {
    private let key = SymmetricKey(size: .bits256)

    private nonisolated static let onePixelPNG = Data(
        base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGP4DwABAQEAsTj2FAAAAABJRU5ErkJggg==")!

    private final class CountingMedia: FullMediaProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        var originalReads: Int { lock.withLock { reads } }

        func preview(for uid: PhotoUID) async throws -> Data { PhotoViewerSessionLeaseTests.onePixelPNG }

        func originalData(for uid: PhotoUID, onProgress: @escaping @Sendable (Double) -> Void) async throws -> Data {
            lock.withLock { reads += 1 }
            return PhotoViewerSessionLeaseTests.onePixelPNG
        }
    }

    private func makeCache() -> ThumbnailCache {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EncryptedMemoriesKit-lease-\(UUID().uuidString)", isDirectory: true)
        let cache = ThumbnailCache(namespace: "lease-\(UUID().uuidString)", rootDirectory: root)
        cache.configure(accountUID: "account-A", key: key)
        return cache
    }

    private func switchAccount(of cache: ThumbnailCache) {
        cache.configure(accountUID: "account-B", key: key)
    }

    private func makeModel(
        media: CountingMedia, previewCache: ThumbnailCache?, originalsCache: ThumbnailCache?
    ) -> PhotoViewerModel {
        let items = ["a", "b"].map {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: $0), captureTime: Date(timeIntervalSince1970: 1),
                mediaType: "image/jpeg")
        }
        return PhotoViewerModel(
            items: items, index: 0,
            feed: ThumbnailFeed(cache: makeCache(), loader: MetadataEmptyThumbnailLoader()),
            media: media, previewCache: previewCache, originalsCache: originalsCache)
    }

    /// Asks for the sharp original and reports how often the provider was read. A refused request reads nothing.
    private func originalReads(of model: PhotoViewerModel, media: CountingMedia) async -> Int {
        model.requestOriginal()
        let deadline = ContinuousClock.now + .seconds(2)
        while media.originalReads == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(100))
        model.stop()
        return media.originalReads
    }

    /// The original has fewer pixels than the first request, so a larger request needs no other read.
    func testAViewerWithoutCachesReadsASmallOriginalOnceForEveryZoom() async {
        let media = CountingMedia()
        let model = makeModel(media: media, previewCache: nil, originalsCache: nil)
        model.requestOriginal(maxPixelSize: 512)
        for await isSharp in Observations({ model.isSharp }) where isSharp { break }

        let reads = await originalReads(of: model, media: media)

        XCTAssertEqual(reads, 1)
    }

    /// A return to a photo shows the preview of the first visit at once and does not decode it again.
    func testAViewerWhoseCachesKeepTheirAccountKeepsThePreviewAndReadsTheOriginal() async {
        let media = CountingMedia()
        let originals = makeCache()
        let model = makeModel(media: media, previewCache: makeCache(), originalsCache: originals)
        model.start()
        for await loads in Observations({ model.finishedLoadCount }) where loads == 1 { break }
        let preview = model.image
        XCTAssertNotNil(preview)
        model.next()
        model.previous()
        XCTAssertTrue(model.image === preview)
        model.requestOriginal()
        for await sharp in Observations({ model.isSharp }) where sharp { break }
        XCTAssertEqual(media.originalReads, 1)
        XCTAssertEqual(originals.diskData(for: model.current.uid), Self.onePixelPNG)
        model.stop()

        let reopened = makeModel(media: media, previewCache: nil, originalsCache: originals)
        reopened.requestOriginal()
        for await ready in Observations({ reopened.isSharp || reopened.originalLoadFailed }) where ready { break }
        XCTAssertTrue(reopened.isSharp)
        XCTAssertEqual(media.originalReads, 1, "the stored original opens without a second download")
        reopened.stop()
    }

    func testAnAccountChangeOfThePreviewCacheStopsTheViewer() async {
        let media = CountingMedia()
        let preview = makeCache()
        let model = makeModel(media: media, previewCache: preview, originalsCache: makeCache())
        switchAccount(of: preview)

        let reads = await originalReads(of: model, media: media)

        XCTAssertEqual(reads, 0)
    }

    func testAnAccountChangeOfTheOriginalsCacheStopsTheViewer() async {
        let media = CountingMedia()
        let originals = makeCache()
        let model = makeModel(media: media, previewCache: makeCache(), originalsCache: originals)
        switchAccount(of: originals)

        let reads = await originalReads(of: model, media: media)

        XCTAssertEqual(reads, 0)
    }

    #if DEBUG
        private final class CaptureCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var captures = 0
            var total: Int { lock.withLock { captures } }
            func next() -> Int {
                lock.withLock {
                    captures += 1
                    return captures
                }
            }
        }

        /// The viewer captures the lease of its originals cache twice, one capture after the other: once as the
        /// lease of the originals cache and once as the lease of its session cache. The account teardown runs off
        /// the main thread, so the account can change between the two captures. The second lease is then current and
        /// only the check of the first lease stops the viewer.
        func testAnAccountChangeBetweenTheTwoLeaseCapturesOfTheOriginalsCacheStopsTheViewer() async {
            let media = CountingMedia()
            let originals = makeCache()
            let counter = CaptureCounter()
            let key = self.key
            originals.setSupportLockProbeForTesting { path, _ in
                guard path == .capture, counter.next() == 2 else { return }
                originals.configure(accountUID: "account-B", key: key)
            }
            defer { originals.setSupportLockProbeForTesting(nil) }
            let model = makeModel(media: media, previewCache: makeCache(), originalsCache: originals)
            XCTAssertEqual(counter.total, 2, "the viewer captures the lease of the originals cache twice")

            model.start()
            XCTAssertEqual(model.startedLoadCount, 0, "the stale viewer must not even start loading a preview")
            let reads = await originalReads(of: model, media: media)

            XCTAssertEqual(reads, 0)
        }
    #endif
}
