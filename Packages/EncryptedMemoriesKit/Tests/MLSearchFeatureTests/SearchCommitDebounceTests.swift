import Foundation
import Testing

@testable import MLSearchFeature

/// A text commit that waits must not run after a newer commit or a structured commit replaced it.
@MainActor @Suite struct SearchCommitDebounceTests {
    private final class Log {
        var commits: [String] = []
    }

    /// A sleep that ends when the test says so, or when the waiting commit is cancelled.
    private func gatedDebounce() -> (SearchCommitDebounce, AsyncStream<Void>.Continuation) {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let debounce = SearchCommitDebounce(sleep: { _ in for await _ in gate {} })
        return (debounce, release)
    }

    @Test func aWaitingCommitRunsOnceWhenItsDelayEnds() async {
        let (debounce, release) = gatedDebounce()
        let log = Log()
        debounce.schedule(after: .milliseconds(280)) { log.commits.append("text") }
        release.finish()
        await debounce.pending?.value
        #expect(log.commits == ["text"])
    }

    @Test func aStructuredCommitThatCancelsTheWaitingCommitIsNotOverwrittenLater() async {
        let (debounce, release) = gatedDebounce()
        let log = Log()
        let waiting = debounce
        waiting.schedule(after: .milliseconds(280)) { log.commits.append("text") }
        let task = waiting.pending
        waiting.cancel()
        release.finish()
        await task?.value
        #expect(log.commits.isEmpty, "the cancelled text commit never runs")
    }

    @Test func aNewerCommitReplacesTheWaitingOne() async {
        let (debounce, release) = gatedDebounce()
        let log = Log()
        debounce.schedule(after: .milliseconds(280)) { log.commits.append("first") }
        let older = debounce.pending
        debounce.schedule(after: .milliseconds(280)) { log.commits.append("second") }
        let newer = debounce.pending
        release.finish()
        await older?.value
        await newer?.value
        #expect(log.commits == ["second"])
    }
}
