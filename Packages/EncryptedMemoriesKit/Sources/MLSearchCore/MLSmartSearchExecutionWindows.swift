import PhotosCore

/// Grants the shared indexer its execution time: while the app is in the foreground, and while a background window runs
/// it. The indexer, its index and its model stay the same; a window creates no second one.
@MainActor
public final class MLSmartSearchExecutionWindows {
    private let lifecycle: MLSmartSearchLifecycle
    private var isForeground: Bool
    private var windowIsOpen = false
    private var transition: Task<Void, Never>?
    /// A window read the saved state and found Smart Search off. Before that read, nobody knows.
    public private(set) var isKnownOff = false

    public init(lifecycle: MLSmartSearchLifecycle, isForeground: Bool) {
        self.lifecycle = lifecycle
        self.isForeground = isForeground
        applyExecution()
    }

    /// Returns when the indexer followed: in the background its current quantum has ended.
    @discardableResult
    public func setForeground(_ isForeground: Bool) -> Task<Void, Never> {
        self.isForeground = isForeground
        return applyExecution()
    }

    /// Runs the index until it is complete, cannot continue, or the task is cancelled.
    public func runWindow() async -> BackgroundWorkUnit.End {
        windowIsOpen = true
        await applyExecution().value
        // The window can come before the controller's start; the start is idempotent and reads the saved state.
        await lifecycle.start()
        isKnownOff = await lifecycle.restoredEnablement == false
        let result = await lifecycle.performBackgroundCatchUp()
        windowIsOpen = false
        await applyExecution().value
        if !isForeground { await lifecycle.releaseMemory() }
        if isKnownOff { return .notNeeded }
        return result == .complete && !Task.isCancelled ? .finished : .deferred
    }

    /// The transitions run in order and each reads the latest state, so the end of a window cannot stop the indexer of
    /// an app that returned to the foreground.
    @discardableResult
    private func applyExecution() -> Task<Void, Never> {
        let previous = transition
        let task = Task { [weak self, lifecycle] in
            await previous?.value
            guard let self else { return }
            await lifecycle.setIndexingExecutionAllowed(isForeground || windowIsOpen)
        }
        transition = task
        return task
    }
}
