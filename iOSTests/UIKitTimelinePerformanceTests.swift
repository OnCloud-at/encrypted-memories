import GridCore
import PhotosCore
import QuartzCore
import Testing
import UIKit

@testable import TimelineUIKitAdapter
@testable import TimelineUIKitFeature

@MainActor
private final class TestTimelineDisplayLink: UIKitTimelineDisplayLinkScheduling {
    var isPaused = true
    var preferredFrameRateRange = CAFrameRateRange.default
    private(set) var invalidationCount = 0
    var onInvalidated: (() -> Void)?
    let onFrame: (UIKitTimelineDisplayFrame) -> Void

    init(onFrame: @escaping (UIKitTimelineDisplayFrame) -> Void) {
        self.onFrame = onFrame
    }

    func invalidate() {
        invalidationCount += 1
        onInvalidated?()
    }

    func fire(timestamp: CFTimeInterval, interval: CFTimeInterval) {
        onFrame(
            UIKitTimelineDisplayFrame(
                timestamp: timestamp,
                targetTimestamp: timestamp + interval,
                duration: interval
            ))
    }
}

@MainActor
private final class TestTimelineDisplayLinkFactory {
    private(set) var links: [TestTimelineDisplayLink] = []

    func make(onFrame: @escaping (UIKitTimelineDisplayFrame) -> Void) -> any UIKitTimelineDisplayLinkScheduling {
        let link = TestTimelineDisplayLink(onFrame: onFrame)
        links.append(link)
        return link
    }
}

@MainActor
private func makeTestHost(
    outcomes: [GridRenderOutcome]
) -> (
    host: UIKitTimelineGridHostView,
    driver: UIKitTimelineDisplayLinkDriver,
    factory: TestTimelineDisplayLinkFactory,
    window: UIWindow
) {
    let factory = TestTimelineDisplayLinkFactory()
    let driver = UIKitTimelineDisplayLinkDriver { factory.make(onFrame: $0) }
    var outcomes = outcomes
    let host = UIKitTimelineGridHostView(displayLink: driver) {
        outcomes.isEmpty ? .drawn(hasPendingWork: false) : outcomes.removeFirst()
    }
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    host.frame = window.bounds
    window.addSubview(host)
    host.layoutIfNeeded()
    return (host, driver, factory, window)
}

@MainActor
@Suite("UIKit timeline 120 Hz")
struct UIKitTimelinePerformanceTests {
    @Test func trueIdleBackgroundAndDetachPauseWithoutInvalidating() throws {
        let setup = makeTestHost(outcomes: Array(repeating: .drawn(hasPendingWork: false), count: 4))
        let link = try #require(setup.factory.links.first)

        link.fire(timestamp: CACurrentMediaTime(), interval: 1.0 / 60.0)
        #expect(!setup.driver.isRunning)
        setup.host.requestRender()
        #expect(setup.driver.isRunning)

        setup.host.hostSceneDidEnterBackground()
        #expect(!setup.driver.isRunning)
        #expect(link.invalidationCount == 0)
        setup.host.hostSceneWillEnterForeground()
        #expect(setup.driver.isRunning)
        #expect(setup.driver.installationCount == 1)

        setup.host.setActive(false)
        #expect(!setup.driver.isRunning)
        setup.host.requestRender()
        #expect(!setup.driver.isRunning)
        setup.host.setActive(true)
        #expect(setup.driver.isRunning)
        #expect(setup.driver.installationCount == 1)

        setup.host.removeFromSuperview()
        #expect(!setup.driver.isRunning)
        #expect(link.invalidationCount == 0)
        setup.window.addSubview(setup.host)
        #expect(setup.driver.isRunning)
        #expect(setup.driver.installationCount == 1)
    }

    @Test func inactiveHostReattachedToForegroundRefreshesSceneStateBeforeActivation() throws {
        let setup = makeTestHost(outcomes: [.drawn(hasPendingWork: false)])
        setup.host.hostSceneDidEnterBackground()
        setup.host.setActive(false)
        setup.host.removeFromSuperview()
        // This host misses the scene's foreground notification while it has no window. Reattachment must
        // refresh the scene state even though its tab stays inactive until the following selection.
        setup.window.addSubview(setup.host)
        #expect(!setup.driver.isRunning)
        setup.host.setActive(true)
        #expect(setup.driver.isRunning)
        #expect(setup.driver.installationCount == 1)
    }

    @Test func repeatedEncodingFailuresStopTheLinkAfterABoundedRetry() throws {
        let failing = makeTestHost(outcomes: Array(repeating: .encodingFailed, count: 10))
        let link = try #require(failing.factory.links.first)
        let base = CACurrentMediaTime()
        var fired = 0
        while failing.driver.isRunning, fired < 10 {
            link.fire(timestamp: base + Double(fired) / 120.0, interval: 1.0 / 120.0)
            fired += 1
        }
        #expect(!failing.driver.isRunning)
        #expect(fired == GridFramePump.maximumEncodingRetries + 1)
    }
}
