import PhotosCore
import XCTest

@testable import PhotoViewerCore

final class ViewerTitleMetadataCoordinatorTests: XCTestCase {
    @MainActor
    func testOnlyNewNeighborsShareAReadAndMissingSlotsResolveIndividually() async {
        let provider = MetadataProvider()
        let items = (0..<6).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "n\($0)"), captureTime: .distantPast, mediaType: "image/jpeg")
        }
        let coordinator = ViewerTitleMetadataCoordinator(metadataProvider: provider, placeNameResolver: nil)
        for index in 2...3 {
            coordinator.prepare(items: items, around: index)
            for item in items[(index - 2)...(index + 2)] {
                let result = await coordinator.resolve(item)
                XCTAssertEqual(result.metadata?.filename, item.uid.nodeID)
            }
        }
        let pages = await provider.pages
        let singles = await provider.requested
        XCTAssertEqual(pages, [["n0", "n1", "n3", "n4"]])
        XCTAssertEqual(singles.sorted(), ["n1", "n2", "n5"])
    }

    @MainActor
    func testOfflineInfoCanReloadOnAConnectionReturn() async throws {
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(network: LibraryNetworkState(isReachable: false)))
        let connection = ConnectionLossWait(state: runtime)
        let item = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "n0"), captureTime: .distantPast, mediaType: "image/jpeg")
        let coordinator = ViewerTitleMetadataCoordinator(
            metadataProvider: OfflineMetadataProvider(runtime: runtime), placeNameResolver: nil,
            connection: connection, infoRereadPause: { _ in XCTFail("An offline read must wait for a connection") })

        let failure = await coordinator.resolveForInfo(item)
        XCTAssertEqual(failure.metadataLoadState, .failed)
        XCTAssertEqual(failure.failureCause, .network)
        let token = try XCTUnwrap(failure.reconnectAfter)
        runtime.update { $0.network = .init() }
        let restored = await connection.waitForRestoration(after: token)
        XCTAssertTrue(restored)

        coordinator.invalidate(item.uid)
        let recovered = await coordinator.resolveForInfo(item)
        XCTAssertEqual(recovered.metadata?.filename, "photo.jpg")
    }

    @MainActor
    func testClosingInfoCancelsItsMetadataReconnectRead() async {
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(network: LibraryNetworkState(isReachable: false)))
        let provider = ReconnectMetadataProvider(runtime: runtime)
        let item = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "n0"), captureTime: .distantPast, mediaType: "image/jpeg")
        let coordinator = ViewerTitleMetadataCoordinator(
            metadataProvider: provider, placeNameResolver: nil, connection: ConnectionLossWait(state: runtime))
        let failure = await coordinator.resolve(item)
        XCTAssertEqual(failure.metadataLoadState, .failed)
        runtime.update { $0.network = .init() }

        let read = Task { await coordinator.resolveAfterConnectionReturn(item) }
        let entered = await provider.gate.waitUntilEntered()
        XCTAssertTrue(entered)
        read.cancel()
        await provider.gate.open()
        _ = await read.value

        let cancelled = await provider.requestWasCancelled
        XCTAssertTrue(cancelled)
        XCTAssertEqual(coordinator.state(for: item.uid).resolution, failure)
    }

    @MainActor
    func testCancelledPrivacyResolutionCanResolveAfterReenabling() async {
        let places = TogglePlaceResolver()
        let item = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "n0"), captureTime: .distantPast, mediaType: "image/jpeg")
        let coordinator = ViewerTitleMetadataCoordinator(
            metadataProvider: MetadataProvider(), placeNameResolver: places)

        let disabled = await coordinator.resolve(item)
        XCTAssertNil(disabled.placeName)
        await places.enable()
        let cached = await coordinator.resolve(item)
        XCTAssertNil(cached.placeName, "cached disabled result is the negative control")
        coordinator.cancelAll()
        let refreshed = await coordinator.resolve(item)
        XCTAssertEqual(refreshed.placeName, "48.0,16.2")
    }
}

private actor ReconnectMetadataProvider: PhotoMetadataProvider {
    let runtime: LibraryRuntimeState
    let gate = Gate()
    private(set) var requestWasCancelled = false

    init(runtime: LibraryRuntimeState) { self.runtime = runtime }

    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
        guard runtime.snapshot().network.isReachable else { throw URLError(.notConnectedToInternet) }
        await gate.wait()
        requestWasCancelled = Task.isCancelled
        return PhotoMetadata(filename: "late.jpg")
    }
}

private struct OfflineMetadataProvider: PhotoMetadataProvider {
    let runtime: LibraryRuntimeState

    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
        guard runtime.snapshot().network.isReachable else { throw URLError(.notConnectedToInternet) }
        return PhotoMetadata(filename: "photo.jpg")
    }
}

final class ViewerTitleFormatterTests: XCTestCase {
    func testMobileTitleKeepsItsPlaceAndMinuteWhileVoiceOverGetsThePosition() {
        let date = Date(timeIntervalSince1970: 1_767_225_610)
        let locale = Locale(identifier: "en_US")
        let first = ViewerTitleFormatter.make(
            captureDate: date, index: 0, total: 25, locationName: "Vienna", layout: .dateAndPlace, locale: locale)
        let second = ViewerTitleFormatter.make(
            captureDate: date.addingTimeInterval(20), index: 1, total: 25, locationName: "Vienna",
            layout: .dateAndPlace, locale: locale)
        XCTAssertEqual(first.line1, "Vienna")
        XCTAssertFalse(first.line2.isEmpty)
        XCTAssertEqual(first.line2, second.line2)
        XCTAssertFalse(second.line2.contains("2 of 25"))
        XCTAssertEqual(second.accessibilityPosition, "2 of 25")
    }
}

private actor MetadataProvider: PhotoMetadataPageProvider {
    private(set) var requested: [String] = []
    private(set) var pages: [[String]] = []

    func metadataPage(for uids: [PhotoUID]) async throws -> PhotoMetadataPage {
        pages.append(uids.map(\.nodeID))
        let values = uids.map { $0.nodeID == "n1" ? nil : PhotoMetadata(filename: $0.nodeID) }
        return (values[...], { true })
    }

    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
        requested.append(uid.nodeID)
        let suffix = Double(uid.nodeID.dropFirst()) ?? 0
        return PhotoMetadata(filename: uid.nodeID, latitude: 48 + suffix / 10, longitude: 16.2)
    }
}

private actor TogglePlaceResolver: PlaceNameResolving {
    private var enabled = false

    func enable() { enabled = true }

    func placeName(latitude: Double, longitude: Double) async -> String? {
        enabled ? String(format: "%.1f,%.1f", latitude, longitude) : nil
    }
}
