import CoreGraphics
import Photos
import PhotosCore
import XCTest

@testable import PhotoLibraryBackupAdapter

/// A pending photo that PhotoKit's default fetch hides must still get its grid tile and its viewer preview: a
/// burst-series main photo, and a photo that the person hides after it was queued. The fake library lists the first
/// only for a fetch with `includeAllBurstAssets` and the second only with `includeHiddenAssets`. That models the
/// worst case for an explicit options object; the real PhotoKit behavior of the second flag is a manual device check.
final class PhotoKitAllBurstLookupTests: XCTestCase {
    private let visible = "visible"
    private let member = "series-member"
    private let hidden = "hidden-after-queueing"

    func testLookupAsksPhotoKitForAllBurstAndHiddenAssetsAndPassesIdentifiersThrough() {
        let recorder = FetchRecorder(library: library)
        let lookup = PhotoKitAllBurstLookup(fetch: recorder.fetch)
        let found = lookup.assets(withLocalIdentifiers: [member, hidden, visible])
        XCTAssertEqual(found.map(\.localIdentifier), [member, hidden, visible])
        XCTAssertEqual(lookup.asset(withLocalIdentifier: member)?.localIdentifier, member)
        XCTAssertNil(lookup.asset(withLocalIdentifier: "deleted"))
        XCTAssertEqual(recorder.identifiers, [[member, hidden, visible], [member], ["deleted"]])
        XCTAssertEqual(recorder.allBurstFlags, [true, true, true])
        XCTAssertEqual(recorder.hiddenFlags, [true, true, true])
    }

    func testThumbnailLoaderFindsASeriesMemberAndAPhotoHiddenAfterQueueing() async {
        let requests = RequestedAssets()
        let missing = MissingReports()
        var loader = PhotoKitLocalThumbnailLoader(request: requests.request, onMissing: missing.report)
        loader.lookup = PhotoKitAllBurstLookup(fetch: library.fetch)
        _ = await loader.thumbnails(for: [uid(member), uid(hidden), uid(visible)], maxPixelSize: 120)
        XCTAssertEqual(Set(requests.identifiers), [member, hidden, visible])
        XCTAssertEqual(missing.reported, [])
    }

    func testThumbnailLoaderWithTheDefaultFetchReportsBothMissing() async {
        let requests = RequestedAssets()
        let missing = MissingReports()
        var loader = PhotoKitLocalThumbnailLoader(request: requests.request, onMissing: missing.report)
        loader.lookup = PhotoKitAllBurstLookup(fetch: defaultOptionsFetch)
        _ = await loader.thumbnails(for: [uid(member), uid(hidden), uid(visible)], maxPixelSize: 120)
        XCTAssertEqual(requests.identifiers, [visible])
        XCTAssertEqual(missing.reported, [[member, hidden]])
    }

    func testViewerPreviewFindsASeriesMemberAndAPhotoHiddenAfterQueueing() async throws {
        var media = PhotoKitLocalMedia(request: RequestedAssets().request)
        media.lookup = PhotoKitAllBurstLookup(fetch: library.fetch)
        for identifier in [member, hidden] {
            let data = try await media.preview(for: uid(identifier), maxPixelSize: 64)
            XCTAssertFalse(data.isEmpty, identifier)
        }
    }

    func testViewerPreviewWithTheDefaultFetchCannotFindEither() async {
        var media = PhotoKitLocalMedia(request: RequestedAssets().request)
        media.lookup = PhotoKitAllBurstLookup(fetch: defaultOptionsFetch)
        for identifier in [member, hidden] {
            do {
                _ = try await media.preview(for: uid(identifier), maxPixelSize: 64)
                XCTFail("the default fetch hides \(identifier)")
            } catch let error as PhotoKitLocalMedia.LocalMediaError {
                XCTAssertEqual(error.errorDescription, PhotoKitLocalMedia.LocalMediaError.unavailable.errorDescription)
            } catch {
                XCTFail("unexpected error \(error)")
            }
        }
    }

    // MARK: - Fake library

    private var library: FakeLibrary {
        FakeLibrary(visible: [visible], hiddenSeriesMembers: [member], hiddenPhotos: [hidden])
    }

    /// The old behavior: the lookup ignores the options it is given and fetches with PhotoKit's defaults.
    private var defaultOptionsFetch: PhotoKitAllBurstLookup.Fetch {
        let library = self.library
        return { identifiers, _ in library.fetch(identifiers, PHFetchOptions()) }
    }

    private func uid(_ name: String) -> PhotoUID { PhotoUID(localPending: .photoLibrary, identifier: name) }
}

private struct FakeLibrary: Sendable {
    let visible: Set<String>
    let hiddenSeriesMembers: Set<String>
    let hiddenPhotos: Set<String>

    /// PhotoKit lists a hidden series member only with `includeAllBurstAssets`, and a hidden photo only with
    /// `includeHiddenAssets`; unknown identifiers are absent.
    func fetch(_ identifiers: [String], _ options: PHFetchOptions) -> [PHAsset] {
        identifiers.filter {
            visible.contains($0)
                || (options.includeAllBurstAssets && hiddenSeriesMembers.contains($0))
                || (options.includeHiddenAssets && hiddenPhotos.contains($0))
        }.map { SeriesAsset(identifier: $0) }
    }
}

private final class SeriesAsset: PHAsset, @unchecked Sendable {
    let identifier: String
    init(identifier: String) {
        self.identifier = identifier
        super.init()
    }
    override var localIdentifier: String { identifier }
}

private final class FetchRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let library: FakeLibrary
    private var asked: [[String]] = []
    private var burstFlags: [Bool] = []
    private var hiddenAssetFlags: [Bool] = []
    init(library: FakeLibrary) { self.library = library }
    var identifiers: [[String]] { lock.withLock { asked } }
    var allBurstFlags: [Bool] { lock.withLock { burstFlags } }
    var hiddenFlags: [Bool] { lock.withLock { hiddenAssetFlags } }
    var fetch: PhotoKitAllBurstLookup.Fetch {
        { [self] identifiers, options in
            lock.withLock {
                asked.append(identifiers)
                burstFlags.append(options.includeAllBurstAssets)
                hiddenAssetFlags.append(options.includeHiddenAssets)
            }
            return library.fetch(identifiers, options)
        }
    }
}

/// An image request that answers every asset with a small image and remembers which assets it was asked for.
private final class RequestedAssets: @unchecked Sendable {
    private let lock = NSLock()
    private var requested: [String] = []
    var identifiers: [String] { lock.withLock { requested } }
    var request: PhotoKitImageRequest {
        { [self] asset, _, _, _, finish in
            lock.withLock { requested.append(asset.localIdentifier) }
            finish(Self.image, false)
            return PHInvalidImageRequestID
        }
    }
    private static let image: CGImage? = CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )?.makeImage()
}

private final class MissingReports: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [[String]] = []
    var reported: [[String]] { lock.withLock { reports } }
    var report: @Sendable ([PhotoUID]) -> Void {
        { [self] uids in lock.withLock { reports.append(uids.map(\.nodeID)) } }
    }
}
