import GridCore
import MediaByteCache
import MediaCacheUIKitAdapter
import PhotosCore
import Testing
import TimelineCore
import TimelineUIKitAdapter
import UIKit
import UploadCore

@testable import TimelineUIKitFeature

@MainActor
@Suite("UIKit grid host missing tiles")
struct UIKitTimelineMissingTilesTests {
    private func uid(_ name: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: name) }

    /// One main-queue turn, so the host's deferred first-content acknowledgement has run.
    private func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// A host in a visible window with its own thumbnail feed and cache folder, removed afterwards.
    private func withHost(_ body: (UIKitTimelineGridHostView, UIKitThumbnailFeed) async -> Void) async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = UIKitThumbnailFeed(cache: ThumbnailCache(rootDirectory: directory), loader: ChromeProbeLoader())
        let host = UIKitTimelineGridHostView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            displayLink: UIKitTimelineDisplayLinkDriver(), renderFrame: { .drawn(hasPendingWork: false) })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(host)
        window.isHidden = false
        defer {
            host.removeFromSuperview()
            window.isHidden = true
        }
        await body(host, feed)
    }

    @Test func sameUIDRevisionCannotAcknowledgeAnEarlierFrame() async {
        let id = uid("same")
        let item = PhotoItem(uid: id, captureTime: Date(timeIntervalSince1970: 1), mediaType: "image/jpeg")
        await withHost { host, feed in
            host.configure(items: [item], contentRevision: 1, thumbnailFeed: feed)
            var callbacks = 0
            host.onFirstContentReady = { callbacks += 1 }
            host.reportFirstRenderedContent(visibleUIDs: [id], isResident: { _ in true }, frameEncoded: true)
            host.configure(items: [item], contentRevision: 2, thumbnailFeed: feed)
            await drainMainQueue()
            #expect(callbacks == 0)
            host.reportFirstRenderedContent(visibleUIDs: [id], isResident: { _ in true }, frameEncoded: true)
            await drainMainQueue()
            #expect(callbacks == 1)
            host.configure(items: [item], contentRevision: 3, thumbnailFeed: feed)
            host.reportFirstRenderedContent(visibleUIDs: [id], isResident: { _ in true }, frameEncoded: true)
            await drainMainQueue()
            #expect(callbacks == 1)
        }
    }

    @Test func refreshedImageEpochCannotAcknowledgeAnEarlierFrame() async {
        let key = PendingSourceKey(kind: .photoLibraryAsset, identifier: "epoch")
        let item = PhotoItem(uid: key.localUID, captureTime: Date(timeIntervalSince1970: 1), mediaType: "image/jpeg")
        let tile = PendingTile(
            key: key, item: item, revision: UploadBackupRevision(rawValue: 1), handoff: nil,
            isSettled: false, badge: .waiting, displayName: "epoch")
        let presenter = PendingTimelinePresenter()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            presenter.onChange = { presentation in
                guard presentation.localUIDs.contains(item.uid) else { return }
                presenter.onChange = nil
                continuation.resume()
            }
            presenter.setPending(PendingBackupSnapshot(membershipRevision: 1, tiles: [tile]), enabled: true)
        }
        await withHost { host, feed in
            host.configure(items: [item], contentRevision: 1, thumbnailFeed: feed)
            var callbacks = 0
            host.onFirstContentReady = { callbacks += 1 }
            host.reportFirstRenderedContent(visibleUIDs: [item.uid], isResident: { _ in true }, frameEncoded: true)
            presenter.noteContentRefreshed([item.uid])
            host.configure(
                items: [item], contentRevision: 1, thumbnailFeed: feed, uploadBadges: presenter.current.uploadBadges)
            await drainMainQueue()
            #expect(callbacks == 0)
            host.reportFirstRenderedContent(visibleUIDs: [item.uid], isResident: { _ in true }, frameEncoded: true)
            await drainMainQueue()
            #expect(callbacks == 1)
            presenter.noteContentRefreshed([item.uid])
            host.configure(
                items: [item], contentRevision: 1, thumbnailFeed: feed, uploadBadges: presenter.current.uploadBadges)
            host.reportFirstRenderedContent(visibleUIDs: [item.uid], isResident: { _ in true }, frameEncoded: true)
            await drainMainQueue()
            #expect(callbacks == 1)
        }
    }
}
