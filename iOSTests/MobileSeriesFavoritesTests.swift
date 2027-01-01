import PhotoViewerCore
import PhotosCore
import SwiftUI
import UIKit
import UploadCore
import XCTest

@testable import EncryptedMemoriesMobile

/// The selection flow runs against `MobileSeriesFavoritesModel`, which the screen renders and which receives the
/// backend operation as a closure. The hosted screen test checks the native bars, the carousel and the filmstrip.
/// SwiftUI exposes no accessibility elements to a hosted test without assistive technology, so the viewer's
/// series button is verified at runtime.
final class MobileSeriesFavoritesTests: XCTestCase {
    // MARK: Selection flow

    @MainActor func testCancelKeepsTheMarkedFavoritesSelected() {
        let probe = FlowProbe()
        let model = probe.makeModel(canSaveFavorites: true)

        model.confirm()
        XCTAssertEqual(probe.finished, 1, "Confirm without a mark only closes the mode")

        probe.finished = 0
        model.toggleFavorite(probe.items[2].uid)
        model.confirm()
        XCTAssertTrue(model.showsSaveChoice, "a marked favorite makes Confirm offer the choice")
        XCTAssertEqual(probe.finished, 0)

        model.showsSaveChoice = false
        XCTAssertTrue(model.selection.isFavorite(probe.items[2].uid))
        XCTAssertEqual(probe.finished, 0)
        XCTAssertTrue(probe.saveCalls.isEmpty)
    }

    @MainActor func testSaveSendsTheSelectionInSeriesOrderAndClosesOnlyThePicker() async {
        let probe = FlowProbe()
        let model = probe.makeModel(canSaveFavorites: true)
        model.toggleFavorite(probe.items[3].uid)
        model.toggleFavorite(probe.items[1].uid)

        await model.saveMarkedFavorites()

        XCTAssertEqual(probe.saveCalls, [[probe.items[1].uid, probe.items[3].uid]])
        XCTAssertEqual(probe.finished, 1)
        XCTAssertEqual(model.operation, .idle)
    }

    @MainActor func testFailureKeepsTheModeOpenAndRetryResumes() async {
        let probe = FlowProbe()
        probe.failuresBeforeSuccess = 1
        let model = probe.makeModel(canSaveFavorites: true)
        model.toggleFavorite(probe.items[0].uid)

        await model.saveMarkedFavorites()
        XCTAssertNotNil(model.failureMessage, "the failure is shown with a retry")
        XCTAssertEqual(probe.finished, 0, "a failed operation must not close the mode or the viewer")
        XCTAssertTrue(model.selection.isFavorite(probe.items[0].uid), "the marks survive for the retry")

        await model.saveMarkedFavorites()
        XCTAssertNil(model.failureMessage)
        XCTAssertEqual(probe.saveCalls.count, 2, "the retry calls the journaled operation again")
        XCTAssertEqual(probe.finished, 1)
        XCTAssertEqual(probe.abandonCalls, 0, "a finished operation has nothing to abandon")
    }

    @MainActor func testAnInterruptedSaveAllowsNewMarksAndReopensWithoutALock() async {
        let probe = FlowProbe()
        let original = probe.items[0].uid
        let other = probe.items[1].uid
        probe.injectedFailure = SeriesDissolutionError.copyNotConfirmed
        let model = probe.makeModel(canSaveFavorites: true)
        model.toggleFavorite(original)
        await model.saveMarkedFavorites()
        model.dismissFailure()
        model.toggleFavorite(other)
        XCTAssertEqual(model.selection.orderedFavoriteUIDs, [original, other])
        model.cancel()
        XCTAssertEqual(probe.abandonCalls, 1)
        let reopened = probe.makeModel(canSaveFavorites: true)
        XCTAssertEqual(reopened.selection.confirmation, .close)
        reopened.toggleFavorite(other)
        probe.injectedFailure = nil
        await reopened.saveMarkedFavorites()
        XCTAssertEqual(probe.saveCalls, [[original], [other]])
        XCTAssertEqual(probe.finished, 2)
    }

    @MainActor func testFailureAlertUsesOnlyItsTypedReason() async {
        let probe = FlowProbe()
        probe.injectedFailure = SeriesDissolutionError.copyNotConfirmed
        let model = probe.makeModel(canSaveFavorites: true)
        model.toggleFavorite(probe.items[0].uid)

        await model.saveMarkedFavorites()

        let reason = SeriesDissolutionError.copyNotConfirmed.errorDescription ?? ""
        XCTAssertEqual(model.failureMessage, reason)
        XCTAssertEqual(model.failureAlertMessage, reason)
        XCTAssertTrue(model.canRetryFailure)
        XCTAssertEqual(probe.saveCalls.count, 1)
        XCTAssertTrue(model.selection.isFavorite(probe.items[0].uid))
        XCTAssertEqual(probe.finished, 0)
    }

    @MainActor func testUnknownFailureHasAnEmptyBodyAndStillPresentsTheAlert() async {
        let probe = FlowProbe()
        probe.injectedFailure = NSError(
            domain: "ExampleSeriesFailure", code: 503,
            userInfo: [NSLocalizedDescriptionKey: "Example service diagnostic"])
        let model = probe.makeModel(canSaveFavorites: true)
        model.toggleFavorite(probe.items[0].uid)

        await model.saveMarkedFavorites()

        XCTAssertEqual(model.failureMessage, Optional.some(""))
        XCTAssertNotNil(model.failureMessage)
        XCTAssertTrue(model.failureMessage != nil)
        XCTAssertEqual(model.failureAlertMessage, "")
        XCTAssertTrue(model.canRetryFailure)
        XCTAssertEqual(probe.saveCalls.count, 1)
    }

    @MainActor func testInvalidSelectionDoesNotOfferRetry() async {
        let probe = FlowProbe()
        probe.injectedFailure = SeriesDissolutionError.invalidSelection
        let model = probe.makeModel(canSaveFavorites: true)
        model.toggleFavorite(probe.items[0].uid)

        await model.saveMarkedFavorites()

        XCTAssertFalse(model.canRetryFailure)
        XCTAssertEqual(model.failureMessage, SeriesDissolutionError.invalidSelection.errorDescription)
        XCTAssertEqual(probe.saveCalls.count, 1)
    }

    @MainActor func testAMissingLibraryServiceReportsItsOwnReasonAndOffersNoRetry() async {
        // The real route: a library model without a backend has no dissolution service. The failure is the
        // missing service, not an own-library refusal, and a retry cannot bring the service back.
        let libraryModel = MobileLibraryModel()
        let seriesUID = PhotoUID(volumeID: "fixture", nodeID: "series-0")
        do {
            try await libraryModel.saveSeriesFavorites(
                seriesMainUID: seriesUID,
                seriesUIDs: [seriesUID],
                favoriteUIDs: [seriesUID]
            ) { _ in }
            XCTFail("Without a backend the operation must fail")
        } catch {
            let presentation = SeriesFailurePresentation(error: error)
            XCTAssertEqual(
                presentation.message, SeriesDissolutionError.libraryUnavailable.errorDescription
            )
            XCTAssertFalse(presentation.canRetry)
        }
    }

    @MainActor func testKnownFailuresKeepMarks() async {
        let probe = FlowProbe()
        probe.injectedFailure = SeriesDissolutionError.notOwnLibrary
        let model = probe.makeModel(canSaveFavorites: true)
        model.toggleFavorite(probe.items[0].uid)

        await model.saveMarkedFavorites()

        XCTAssertEqual(model.failureAlertMessage, SeriesDissolutionError.notOwnLibrary.errorDescription)
        XCTAssertFalse(model.canRetryFailure)
        XCTAssertEqual(probe.saveCalls.count, 1)
        XCTAssertTrue(model.selection.isFavorite(probe.items[0].uid))
        XCTAssertEqual(probe.finished, 0)
    }

    @MainActor func testUnknownFailureRetriesOnlyOnRequestWithTheSameMarks() async {
        let probe = FlowProbe()
        probe.injectedFailure = NSError(domain: "ExampleSeriesFailure", code: 503)
        let model = probe.makeModel(canSaveFavorites: true)
        model.toggleFavorite(probe.items[0].uid)

        await model.saveMarkedFavorites()
        XCTAssertEqual(probe.saveCalls, [[probe.items[0].uid]])

        probe.injectedFailure = nil
        await model.saveMarkedFavorites()

        XCTAssertEqual(probe.saveCalls, [[probe.items[0].uid], [probe.items[0].uid]])
        XCTAssertEqual(probe.finished, 1)
        XCTAssertEqual(probe.abandonCalls, 0)
    }

    @MainActor func testLeavingTheModeAfterAFailureAbandonsThePendingOperation() async {
        let probe = FlowProbe()
        probe.failuresBeforeSuccess = 1
        let model = probe.makeModel(canSaveFavorites: true)
        model.toggleFavorite(probe.items[0].uid)
        await model.saveMarkedFavorites()
        model.dismissFailure()

        model.cancel()

        XCTAssertEqual(probe.abandonCalls, 1, "no later activation may finish what the user left")
        XCTAssertEqual(probe.finished, 1)

        let untouched = FlowProbe()
        untouched.makeModel(canSaveFavorites: true).cancel()
        XCTAssertEqual(untouched.abandonCalls, 0, "Cancel without an attempt touches no journal")
    }

    @MainActor func testSeriesOutsideTheOwnLibraryIsBrowseOnly() {
        let probe = FlowProbe()
        let model = probe.makeModel(canSaveFavorites: false)

        model.toggleFavorite(probe.items[0].uid)
        model.confirm()

        XCTAssertFalse(model.showsSaveChoice)
        XCTAssertTrue(model.selection.favoriteUIDs.isEmpty)
        XCTAssertTrue(probe.saveCalls.isEmpty)
    }

    // MARK: Hosted screens

    @MainActor func testSelectFavoritesScreenShowsBarActionsCarouselAndFilmstrip() async throws {
        let hosted = try await HostedLibrary()
        defer { hosted.tearDown() }
        let items = Array(hosted.fixture.items.prefix(5))
        let model = MobileSeriesFavoritesModel(
            request: MobileSeriesSelectionRequest(seriesMainUID: items[0].uid, items: items, focusedUID: items[1].uid),
            canSaveFavorites: true,
            saveFavorites: { _, _ in },
            abandonSave: {},
            onFinished: {}
        )
        let cover = CoverContent()
        try await hosted.install(CoverHost(cover: cover))
        var noAnimation = Transaction()
        noAnimation.disablesAnimations = true
        withTransaction(noAnimation) {
            cover.content = AnyView(MobileSeriesFavoritesScreen(model: model, libraryModel: hosted.libraryModel))
        }
        try await Task.sleep(for: .seconds(1))
        _ = try await pollUntil {
            hosted.root.presentedViewController.flatMap {
                Self.firstView(of: MobileViewerFilmstripCollectionView.self, in: $0.view)
            } != nil
        }

        let screen = try XCTUnwrap(hosted.root.presentedViewController, "the mode is a full-screen cover")
        let bar = try XCTUnwrap(Self.firstView(of: UINavigationBar.self, in: screen.view))
        XCTAssertEqual(bar.topItem?.title, String(localized: "series.select_favorites_title"))
        XCTAssertFalse(Self.leadingItems(of: bar).isEmpty, "Cancel leads the bar")
        XCTAssertFalse(Self.trailingItems(of: bar).isEmpty, "Confirm trails the bar")
        let strip = try XCTUnwrap(Self.firstView(of: MobileViewerFilmstripCollectionView.self, in: screen.view))
        XCTAssertEqual(strip.numberOfItems(inSection: 0), items.count, "the filmstrip shows every photo of the series")
        XCTAssertTrue(
            Self.allViews(of: UIScrollView.self, in: screen.view).contains { !($0 is UICollectionView) },
            "the carousel pages horizontally above the filmstrip")
    }

    // MARK: Helpers

    /// SwiftUI places toolbar items in item groups on current iOS, not in the legacy bar button arrays.
    private static func leadingItems(of bar: UINavigationBar) -> [UIBarButtonItem] {
        guard let item = bar.topItem else { return [] }
        return (item.leftBarButtonItems ?? []) + item.leadingItemGroups.flatMap(\.barButtonItems)
    }

    private static func trailingItems(of bar: UINavigationBar) -> [UIBarButtonItem] {
        guard let item = bar.topItem else { return [] }
        return (item.rightBarButtonItems ?? []) + item.trailingItemGroups.flatMap(\.barButtonItems)
    }

    private static func allViews<T: UIView>(of type: T.Type, in root: UIView) -> [T] {
        let own = (root as? T).map { [$0] } ?? []
        return own + root.subviews.flatMap { allViews(of: type, in: $0) }
    }

    private static func firstView<T: UIView>(of type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = firstView(of: type, in: subview) { return match }
        }
        return nil
    }
}

/// Records what the selection mode asks of its host.
@MainActor private final class FlowProbe {
    let items: [PhotoItem] = (0..<4).map { index in
        PhotoItem(
            uid: PhotoUID(volumeID: "fixture", nodeID: "series-\(index)"),
            captureTime: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
            mediaType: "image/jpeg")
    }
    var finished = 0
    var saveCalls: [[PhotoUID]] = []
    var abandonCalls = 0
    var failuresBeforeSuccess = 0
    var injectedFailure: (any Error)?

    func makeModel(canSaveFavorites: Bool) -> MobileSeriesFavoritesModel {
        MobileSeriesFavoritesModel(
            request: MobileSeriesSelectionRequest(seriesMainUID: items[0].uid, items: items, focusedUID: items[0].uid),
            canSaveFavorites: canSaveFavorites,
            saveFavorites: { [self] favoriteUIDs, onProgress in
                saveCalls.append(favoriteUIDs)
                onProgress(.init(index: 0, count: favoriteUIDs.count, fraction: 0.4))
                if failuresBeforeSuccess > 0 {
                    failuresBeforeSuccess -= 1
                    throw SeriesDissolutionError.copyNotConfirmed
                }
                if let injectedFailure { throw injectedFailure }
            },
            abandonSave: { [self] in abandonCalls += 1 },
            onFinished: { [self] in finished += 1 }
        )
    }
}

/// A key window with the signed-in fixture library. The installed root view presents the screen under test.
@MainActor private final class HostedLibrary {
    let fixture: MobileSignedInFixture
    let libraryModel = MobileLibraryModel()
    let root = UIHostingController(rootView: AnyView(Color.black))
    private let hosted: HostedTestWindow

    init() async throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        fixture = try await MobileSignedInFixture(itemsPerSection: 6)
        fixture.install(into: libraryModel)
        hosted = HostedTestWindow(scene: scene)
        hosted.window.rootViewController = root
        hosted.window.makeKeyAndVisible()
    }

    func install(_ host: some View) async throws {
        root.rootView = AnyView(host)
        try await Task.sleep(for: .milliseconds(300))
    }

    func tearDown() {
        root.presentedViewController?.dismiss(animated: false)
        hosted.close()
        fixture.removeCache()
    }
}

@MainActor @Observable private final class CoverContent {
    var content: AnyView?
}

private struct CoverHost: View {
    let cover: CoverContent

    var body: some View {
        Color.black
            .ignoresSafeArea()
            .fullScreenCover(
                isPresented: Binding(get: { cover.content != nil }, set: { if !$0 { cover.content = nil } })
            ) {
                cover.content
            }
    }
}
