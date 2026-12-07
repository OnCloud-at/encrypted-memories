import AVFoundation
import AlbumCore
import LibrarySourceRuntime
import MLSearchCore
import MediaCacheUIKitAdapter
import PhotosCore
import Testing
import UIKit
import XCTest

@testable import EncryptedMemoriesMobile
@testable import ProtonDriveBackend

/// The view and all of its subviews, depth first.
@MainActor func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap(descendants)
}

/// Every item of the window's navigation bars, in all groups. A vertical bar (iPhone Duo) keeps a prominent action,
/// such as Done in selection mode, in the pinned trailing group.
@MainActor func navigationBarItems(in window: UIWindow) -> [UIBarButtonItem] {
    descendants(window).compactMap { $0 as? UINavigationBar }.flatMap { $0.items ?? [] }.flatMap { item in
        let groups =
            item.leadingItemGroups + item.centerItemGroups + item.trailingItemGroups
            + [item.pinnedTrailingGroup].compactMap { $0 }
        return (item.leftBarButtonItems ?? []) + (item.rightBarButtonItems ?? []) + groups.flatMap(\.barButtonItems)
    }
}

/// Every visible accessibility element below `root`, including the elements that SwiftUI exposes inside a hosting
/// view, such as one button of a grouped toolbar item.
@MainActor func visibleAccessibilityElements(in root: NSObject) -> [NSObject] {
    if let view = root as? UIView, view.isHidden || view.alpha < 0.01 || view.accessibilityElementsHidden { return [] }
    var found = root.isAccessibilityElement ? [root] : []
    if let container = root as? UIView {
        for case let element as NSObject in container.accessibilityElements ?? [] {
            found += visibleAccessibilityElements(in: element)
        }
        return found + container.subviews.flatMap { visibleAccessibilityElements(in: $0) }
    }
    let count = root.accessibilityElementCount()
    guard count != NSNotFound, count > 0 else { return found }
    for index in 0..<count {
        if let element = root.accessibilityElement(at: index) as? NSObject {
            found += visibleAccessibilityElements(in: element)
        }
    }
    return found
}

/// The enabled bar button control that shows the SF Symbol `symbol`. SwiftUI renders the buttons of a grouped toolbar
/// item, such as the viewer's Favorite, Add to Album and Info capsule, without a separate UIBarButtonItem.
@MainActor func barButtonControl(showing symbol: String, in window: UIWindow) -> UIControl? {
    descendants(window).compactMap { $0 as? UIControl }.first { control in
        String(describing: type(of: control)).contains("BarButton") && control.isUserInteractionEnabled
            && String(describing: control).contains(symbol)
    }
}

/// The first visible accessibility element with `label` below `root`.
@MainActor func visibleAccessibilityElement(labelled label: String, in root: NSObject) -> NSObject? {
    visibleAccessibilityElements(in: root).first { $0.accessibilityLabel == label }
}

/// The failure net of every hosted test wait for a state that must come. A wait ends as soon as its state holds, so a
/// free runner never reaches the net; it only ends a wait whose state never comes. The hosted runner is often much
/// slower: the same 231 hosted tests took 2520 s in one merge queue run and 199 s in another, one case waited 423 s
/// for its page (#1696, #1723), and short deadlines failed correct tests there. Do not shorten it for a wait that must
/// succeed. A short window that proves that nothing happens keeps its own short timeout.
let hostedWaitLimit: Duration = .seconds(600)

/// `hostedWaitLimit` in seconds, for an XCTest expectation.
let hostedWaitLimitSeconds = TimeInterval(hostedWaitLimit.components.seconds)

extension Trait where Self == TimeLimitTrait {
    /// The time limit of a hosted test that waits with `hostedWaitLimit`. It only ends a hung test: it allows three
    /// such waits and exceeds the slowest whole case seen on a hosted runner (1262 s, #1723).
    static var hostedTimeLimit: Self { .timeLimit(.minutes(30)) }
}

/// Checks `condition` every `interval` until it holds or `timeout` has passed, then checks it once more.
/// Returns whether it held at the last check. The condition runs on the caller's isolation.
func pollUntil(
    timeout: Duration = hostedWaitLimit, every interval: Duration = .milliseconds(10),
    isolation: isolated (any Actor)? = #isolation, _ condition: () async -> Bool
) async throws -> Bool {
    try await poll(timeout: timeout, isolation: isolation, pause: { try await Task.sleep(for: interval) }, condition)
}

/// Pauses `player` and moves it to `seconds` without waiting for the seek completion handler, as the viewer's scrubber
/// does, then waits until the paused player shows that time. AVPlayer documents no time limit for calling that handler.
/// A hosted run of a video test made no progress for 68 minutes; the blocked call was not identified, and this wait
/// had no time limit then (#1406).
/// Fails the test with the observed time and status, and throws, when the target is not reached within `timeout`.
@MainActor func pauseAndSeek(_ player: AVPlayer, to seconds: Double, timeout: Duration = hostedWaitLimit) async throws {
    player.pause()
    player.seek(
        to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero,
        completionHandler: { _ in })
    let reached = try await pollUntil(timeout: timeout, every: .milliseconds(50)) {
        player.timeControlStatus == .paused && abs(player.currentTime().seconds - seconds) < 0.1
    }
    guard reached else {
        let status =
            switch player.timeControlStatus {
            case .paused: "paused"
            case .waitingToPlayAtSpecifiedRate: "waiting to play"
            case .playing: "playing"
            @unknown default: "unknown"
            }
        let message =
            "SETUP: the paused player must reach \(seconds) s; observed \(player.currentTime().seconds) s, \(status)"
        XCTFail(message)
        throw VideoSeekSetupTimeout()
    }
}

/// `pauseAndSeek` did not reach its target; the test failure carries the details.
struct VideoSeekSetupTimeout: Error {}

/// Like `pollUntil`, but yields to other tasks between checks instead of sleeping.
func yieldUntil(
    timeout: Duration = hostedWaitLimit, isolation: isolated (any Actor)? = #isolation, _ condition: () async -> Bool
) async -> Bool {
    await poll(timeout: timeout, isolation: isolation, pause: { await Task.yield() }, condition)
}

private func poll(
    timeout: Duration, isolation: isolated (any Actor)?, pause: () async throws -> Void,
    _ condition: () async -> Bool
) async rethrows -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try await pause()
    }
    return await condition()
}

/// Installs a source analysis runtime without album sources into `model`. With an authority, the runtime first
/// admits the fixture photos with that authority and generation.
@MainActor func installSourceRuntime(
    into model: MobileLibraryModel, fixture: MobileSignedInFixture, feed: UIKitThumbnailFeed? = nil,
    startingWith authority: SourceInventoryAuthority? = nil, generation: UInt64 = 0
) async -> LibrarySourceAnalysisRuntime {
    let coordinator = LibrarySourceCoordinator(
        remote: NoLibrarySources(), thumbnailLoader: fixture.backend, inventoryStore: nil)
    await coordinator.prepare()
    let runtime = LibrarySourceAnalysisRuntime(
        coordinator: coordinator, feed: (feed ?? fixture.feed).feedCore,
        assets: MLAssetUniverse(), initiallyActive: false, onAssetsChanged: {})
    if let authority {
        #expect(
            await runtime.start(primaryItems: fixture.items, authority: authority, generation: generation)
                == .accepted)
    }
    model.installIsolatedSourceAnalysisForTests(runtime)
    return runtime
}

/// A library without album sources.
private struct NoLibrarySources: LibrarySourceRemoteBackend {
    func librarySourceLocators() async throws -> [AlbumNodeIdentifier] { [] }
    func librarySourceItems(for _: AlbumNodeIdentifier) async throws -> [LibrarySourceItem] { [] }
}

extension XCTestCase {
    /// Attaches a screenshot of `window` and, when `ENCRYPTED_MEMORIES_UI_SNAPSHOT_DIR` is set, saves it there.
    @MainActor func snapshot(_ window: UIWindow, _ name: String) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let data = image.pngData() { writeArtifact("\(name).png", data) }
    }

    func writeArtifact(_ name: String, _ data: Data) {
        guard let directory = ProcessInfo.processInfo.environment["ENCRYPTED_MEMORIES_UI_SNAPSHOT_DIR"] else { return }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? data.write(to: url.appendingPathComponent(name))
    }
}

/// The first view controller of `type` in `controller` and its children, depth first.
@MainActor func firstViewController<T: UIViewController>(_ type: T.Type, in controller: UIViewController?) -> T? {
    guard let controller else { return nil }
    if let match = controller as? T { return match }
    return controller.children.lazy.compactMap { firstViewController(type, in: $0) }.first
}
