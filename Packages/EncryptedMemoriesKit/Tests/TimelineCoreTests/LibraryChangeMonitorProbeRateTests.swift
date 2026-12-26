import Foundation
import PhotosCore
import Testing

@testable import TimelineCore

/// Each event probe costs one request, even when the library is idle.
@Suite struct LibraryChangeMonitorProbeRateTests {
    #if DEBUG
        @Test(.timeLimit(.minutes(1)))
        func theWindowChangesTheIntervalSinceTheLastProbe() async throws {
            let clock = TimelineRefreshTestClock()
            let provider = IdleProbeCounter()
            let monitor = LibraryChangeMonitor(clock: clock.dependency)
            await monitor.setWindowInFront(true)
            await monitor.start(provider: provider, initialToken: "idle") {
                Issue.record("An unchanged token must not start a refresh")
                return .retry
            }
            try #require(await clock.waitForSleepCount(1))
            #expect(clock.requestedSleeps.last == .seconds(5))
            clock.advance(by: .seconds(2))
            await monitor.setWindowInFront(false)
            try #require(await clock.waitForSleepCount(2))
            #expect(clock.requestedSleeps.last == .seconds(58))
            clock.advance(by: .seconds(58))
            try #require(await clock.waitForSleepCount(3))
            #expect(await provider.count == 1)
            #expect(clock.requestedSleeps.last == .seconds(60))
            clock.advance(by: .seconds(2))
            await monitor.setWindowInFront(true)
            try #require(await clock.waitForSleepCount(4))
            #expect(clock.requestedSleeps.last == .seconds(3))
            clock.advance(by: .seconds(3))
            try #require(await clock.waitForSleepCount(5))
            #expect(await provider.count == 2)
            #expect(await !monitor.takeForegroundReturn(), "An unchanged check ends the return")
            await monitor.stop()
        }

        @Test(.timeLimit(.minutes(1)), arguments: [(5, 720), (15, 240), (30, 120)])
        func anIdleLibraryIsProbedOncePerIntervalAndNeverRefreshed(seconds: Int, probesPerHour: Int) async {
            let clock = TimelineRefreshTestClock()
            let provider = IdleProbeCounter()
            let interval = Duration.seconds(seconds)
            let monitor = LibraryChangeMonitor(clock: clock.dependency)
            await monitor.start(
                provider: provider,
                policy: LibraryChangePollingPolicy(interval: interval, failureInterval: .seconds(30)),
                initialToken: "idle"
            ) {
                Issue.record("An unchanged token must not start a refresh")
                return .refreshed(token: "idle")
            }

            // The seeded baseline delays the first probe by one interval; each advance then sends one probe.
            #expect(await clock.waitForSleepCount(1))
            for probe in 1...probesPerHour {
                clock.advance(by: interval)
                #expect(await clock.waitForSleepCount(probe + 1), "probe \(probe) did not finish")
            }
            #expect(await provider.count == probesPerHour)
            await monitor.stop()
        }
    #endif
}

private actor IdleProbeCounter: LibraryChangeTokenProvider {
    private(set) var count = 0

    func libraryChangeToken() async throws -> String {
        count += 1
        return "idle"
    }
}
