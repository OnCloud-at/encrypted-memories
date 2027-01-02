import AlbumCore
import AlbumsFeature
import PhotosCore
import SwiftUI
import XCTest

@testable import EncryptedMemoriesMobile

/// The offline UI test scenario sets the network to unreachable while the real path monitor also reports paths. On a
/// loaded runner the monitor's first path can arrive after the scenario started, as in queue run 43681214842.
final class MobileFixtureOfflineNetworkTests: XCTestCase {
    @MainActor func testTheOfflineScenarioStaysOfflineWhenAPlatformPathArrivesLater() async throws {
        let state = LibraryRuntimeState.makeProcessState()
        let offline = MobileFixtureOfflineNetwork(state: state)
        // The platform reports a usable path after the scenario started, then once more.
        for _ in 0..<2 {
            try await Task.sleep(for: .milliseconds(50))
            state.update { $0.network = LibraryNetworkState(isReachable: true) }
        }
        let stayedOffline = try await pollUntil { !state.snapshot().network.isReachable }
        XCTAssertTrue(stayedOffline, "a later platform path made the offline scenario reachable")
        XCTAssertTrue(state.snapshot().network.isDetermined)
        withExtendedLifetime(offline) {}
    }

    @MainActor func testFailedAlbumListsReloadOnReconnect() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let fixture = try await MobileSignedInFixture(itemsPerSection: 1)
        defer { fixture.removeCache() }
        let model = MobileLibraryModel()
        model.installIsolatedLibrary(
            session: fixture.session, store: MobileAccountRuntime.shared.sessionModel.sessionStore,
            backend: fixture.backend, sections: fixture.sections, thumbnailFeed: fixture.feed,
            albums: AlbumsRepository(
                catalogBackend: fixture.albums, writeBackend: fixture.albums,
                capabilities: MobileFixtureAlbums.capabilities))
        let albums = try XCTUnwrap(model.albumActions)
        let hosted = HostedTestWindow(scene: scene)
        defer {
            hosted.window.rootViewController?.presentedViewController?.dismiss(animated: false)
            hosted.close()
            LibraryRuntimeState.shared.update { $0.network = LibraryNetworkState() }
        }

        /// Shows `view` without a connection, brings the connection back and expects its lists without a tap.
        func verifyReload(of view: some View, shows lists: () -> [AlbumFailurePresentation?]) async throws {
            var offline: MobileFixtureOfflineNetwork? = MobileFixtureOfflineNetwork()
            fixture.albums.failListing(with: URLError(.notConnectedToInternet))
            hosted.window.rootViewController = UIHostingController(rootView: view)
            hosted.window.makeKeyAndVisible()
            let failed = try await pollUntil { lists().allSatisfy { $0 != nil } }
            XCTAssertTrue(failed, "SETUP: the album lists must fail without a connection")
            fixture.albums.failListing(with: nil)
            withExtendedLifetime(offline) {}
            offline = nil
            LibraryRuntimeState.shared.update { $0.network = LibraryNetworkState() }
            let loaded = try await pollUntil {
                !albums.isLoading && !albums.isLoadingShared && lists().allSatisfy { $0 == nil }
            }
            XCTAssertTrue(loaded, "The failed album lists must load again when the connection returns")
        }

        try await verifyReload(
            of: MobileCollectionsScreen(path: .constant([])).environment(model).environment(MobileSceneContext())
        ) { [albums.loadFailure, albums.sharedLoadFailure] }
        let photos = fixture.items.map(\.uid)
        try await verifyReload(
            of: AlbumAddButton(coordinator: albums, photoUIDs: photos, request: .constant(AlbumAddRequest(photos)))
        ) { [albums.loadFailure] }
    }
}
