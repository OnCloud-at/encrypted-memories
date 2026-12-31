import GridCore
import MediaByteCache
import MediaCacheUIKitAdapter
import PhotosCore
import Testing
import UIKit

@testable import EncryptedMemoriesMobile
@testable import TimelineUIKitFeature

@Suite(.serialized) @MainActor
struct TimelineContextMenuTests {
    @Test func copiedProviderOutlivesItsGridController() async throws {
        // Synthetic JPEG bytes are not decodable; this test keeps location to test the copied provider.
        try await SharingLocationPreferenceLease.with(storedValue: false) {
            let pasteboard = UIPasteboard.withUniqueName()
            defer { UIPasteboard.remove(withName: pasteboard.name) }
            var host: UIKitTimelineGridHostView? = UIKitTimelineGridHostView()
            host?.dragOutProvider = TestOriginalProvider()
            weak let weakController = host?.dragOutController
            let photo = PhotoItem(
                uid: PhotoUID(volumeID: "menu-test", nodeID: "copy"),
                captureTime: Date(), mediaType: "image/jpeg")
            host?.dragOutController?.copyToPasteboard(items: [photo], pasteboard: pasteboard)
            host = nil
            #expect(weakController == nil)
            let provider = try #require(pasteboard.itemProviders.first)
            let data: Data = try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadFileRepresentation(forTypeIdentifier: "public.jpeg") { url, error in
                    do {
                        if let error { throw error }
                        guard let url else { throw CocoaError(.fileNoSuchFile) }
                        continuation.resume(returning: try Data(contentsOf: url))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            #expect(data == Data([1, 2, 3]))
        }
    }

    @Test(arguments: ["share", "copy", "drag"])
    func outboundProvidersWithUnsetPreferenceRemoveGPSAndKeepLens(route: String) async throws {
        try await SharingLocationPreferenceLease.with(storedValue: nil) {
            #expect(UserDefaults.standard.object(forKey: AppSettingsKey.removeLocationWhenSharing) == nil)
            let original = try LocatedShareTestImage.makeLocatedJPEG()
            #expect(LocatedShareTestImage.locationProperties(of: original) != nil)
            let fixture = try await Fixture()
            defer { fixture.close() }
            fixture.host.dragOutProvider = LocatedOriginalProvider(bytes: original)
            let controller = try #require(fixture.host.dragOutController)
            let provider: NSItemProvider
            let pasteboard = UIPasteboard.withUniqueName()
            defer { UIPasteboard.remove(withName: pasteboard.name) }
            switch route {
            case "share":
                var configuration: UIActivityItemsConfiguration?
                controller.makeActivityViewController = { items in
                    configuration = items
                    return UIActivityViewController(activityItemsConfiguration: items)
                }
                let sections = controller.makeActionMenu(items: [fixture.photos[0]]).children.compactMap {
                    $0 as? UIMenu
                }
                let share = try #require(
                    sections.flatMap(\.children).compactMap { $0 as? UIAction }.first {
                        $0.identifier.rawValue == "share"
                    })
                UIButton().sendAction(share)
                provider = try #require(configuration?.itemProvidersForActivityItemsConfiguration.first)
            case "copy":
                controller.copyToPasteboard(items: [fixture.photos[0]], pasteboard: pasteboard)
                provider = try #require(pasteboard.itemProviders.first)
            default:
                let drag = UIDragInteraction(delegate: controller)
                let session = TestDragSession(point: try fixture.center(of: 0))
                provider = try #require(
                    controller.dragInteraction(drag, itemsForBeginning: session).first?.itemProvider)
            }
            let shared: Data = try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadFileRepresentation(forTypeIdentifier: "public.jpeg") { url, error in
                    do {
                        if let error { throw error }
                        guard let url else { throw CocoaError(.fileNoSuchFile) }
                        continuation.resume(returning: try Data(contentsOf: url))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            #expect(LocatedShareTestImage.locationProperties(of: shared) == nil)
            #expect(LocatedShareTestImage.lensModel(of: shared) == LocatedShareTestImage.lensModel)
            #expect(LocatedShareTestImage.locationProperties(of: original) != nil)
        }
    }

    @Test func contextActionsPresentExplicitItems() {
        let menu = MobileGridContextMenuController()
        let model = MobileLibraryModel()
        let router = MobileViewerRouter()
        let photo = PhotoItem(
            uid: PhotoUID(volumeID: "menu-test", nodeID: "explicit"),
            captureTime: Date(), mediaType: "image/jpeg")
        menu.perform(.information, items: [photo], model: model, router: router)
        #expect(router.presentation?.items == [photo])
        #expect(router.presentation?.showsInfoInitially == true)
        menu.perform(.trash, items: [photo], model: model, router: router)
        #expect(menu.trashItems?.uids == [photo.uid])
        #expect(menu.trashItems?.title == L10n.string("trash.delete_one"))
        let video = PhotoItem(
            uid: PhotoUID(volumeID: "menu-test", nodeID: "video"),
            captureTime: .distantPast, mediaType: "video/mp4")
        menu.perform(.trash, items: [photo, video], model: model, router: router)
        #expect(menu.trashItems?.uids == [photo.uid, video.uid])
        #expect(menu.trashItems?.title == L10n.string("trash.delete_items \(2)"))
        menu.perform(.addToAlbum, items: [photo], model: model, router: router)
        #expect(menu.albumItems?.photos == [photo])
    }

    @MainActor private final class Fixture {
        private let hosted: HostedTestWindow
        var window: UIWindow { hosted.window }
        let host = UIKitTimelineGridHostView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let feed: UIKitThumbnailFeed
        let photos = (0..<3).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "menu-test", nodeID: "photo-\($0)"),
                captureTime: Date(), mediaType: "image/jpeg")
        }

        init(mode: TileContentDisplayMode = .squareFillCrop) async throws {
            let scene = try #require(UIApplication.shared.foregroundWindowScene)
            let cache = ThumbnailCache(rootDirectory: root)
            feed = UIKitThumbnailFeed(cache: cache, loader: EmptyThumbnailLoader())
            let bitmap = UIGraphicsImageRenderer(size: CGSize(width: 90, height: 60)).image { context in
                UIColor.blue.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 90, height: 60))
            }
            let data = try #require(bitmap.jpegData(compressionQuality: 1))
            for photo in photos { await cache.store(data, for: photo.uid) }
            _ = await feed.warmDecoded(photos.map(\.uid))
            host.configure(
                items: photos, thumbnailFeed: feed, level: 0,
                fillOrder: .topLeading, displayMode: mode, selectionMode: false)
            host.dragOutProvider = TestOriginalProvider()
            // The window joins the scene only after the last statement that can throw.
            hosted = HostedTestWindow(scene: scene)
            let presenter = UIViewController()
            window.rootViewController = presenter
            presenter.view.addSubview(host)
            window.isHidden = false
        }

        func close() {
            host.setActive(false)
            hosted.close()
        }

        func center(of index: Int) throws -> CGPoint {
            let context = try #require(host.currentGridContext())
            let slot = try #require(
                context.engine.slotRect(
                    flatIndex: index, level: context.level, width: host.bounds.width,
                    columnPhase: host.committedPhase))
            return CGPoint(x: slot.midX, y: slot.midY)
        }
    }
}

private struct EmptyThumbnailLoader: ThumbnailBatchLoader {
    func loadThumbnails(
        for uids: [PhotoUID],
        onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
    ) async -> ThumbnailBatchLoadResult {
        .delivered
    }
}

private struct TestOriginalProvider: OriginalFileProvider {
    func writeOriginal(
        for uid: PhotoUID, to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellation()
        try Data([1, 2, 3]).write(to: destination)
        onProgress(1)
    }
}

@MainActor private final class TestDragSession: NSObject, UIDragSession {
    let point: CGPoint
    init(point: CGPoint) { self.point = point }
    var items: [UIDragItem] = []
    var localContext: Any?
    var allowsMoveOperation: Bool { false }
    var isRestrictedToDraggingApplication: Bool { false }
    func location(in view: UIView) -> CGPoint { point }
    func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool { false }
    func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool { false }
}

private struct LocatedOriginalProvider: OriginalFileProvider {
    let bytes: Data
    func writeOriginal(
        for uid: PhotoUID, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try bytes.write(to: destination)
        onProgress(1)
    }
}
