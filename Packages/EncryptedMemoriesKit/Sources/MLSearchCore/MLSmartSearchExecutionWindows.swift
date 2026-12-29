import PhotosCore

/// Grants the shared indexer time while the app is active or a background window owns the index turn.
@MainActor
public final class MLSmartSearchExecutionWindows {
    private let lifecycle: MLSmartSearchLifecycle
    private var isForeground: Bool
    private var windowIsOpen = false
    private var releaseAfterWindow = false
    private var transition: WorkCompletion?

    public init(lifecycle: MLSmartSearchLifecycle, isForeground: Bool) {
        self.lifecycle = lifecycle
        self.isForeground = isForeground
        applyExecution()
    }

    /// The observer can leave when its grace expires even if the current index quantum is still stopping.
    @discardableResult
    public func setForeground(_ isForeground: Bool) -> @MainActor () async -> Void {
        self.isForeground = isForeground
        let completion = applyExecution()
        return { await completion.wait() }
    }

    public func runWindow() async -> BackgroundWorkUnit.End {
        windowIsOpen = true
        await applyExecution().wait()
        if !Task.isCancelled { await lifecycle.start() }
        let isOff = await lifecycle.restoredEnablement == false
        let result: MLBackgroundProcessingResult = isOff ? .deferred : await lifecycle.performBackgroundCatchUp()
        windowIsOpen = false
        releaseAfterWindow = !isForeground
        await applyExecution().wait()
        guard !Task.isCancelled else { return .interrupted }
        switch result {
        case .complete: return .ran
        case .deferred: return .notNeeded
        case .cancelled: return .interrupted
        }
    }

    /// One worker applies the latest requested state. Losing an observer never queues another worker.
    @discardableResult
    private func applyExecution() -> WorkCompletion {
        if let transition { return transition }
        let completion = WorkCompletion()
        transition = completion
        Task { [weak self, lifecycle] in
            defer { completion.finish() }
            while let self {
                let allowed = isForeground || windowIsOpen
                await lifecycle.setIndexingExecutionAllowed(allowed)
                guard allowed == (isForeground || windowIsOpen) else { continue }
                // The observer can be cancelled before the index stops. Only this worker joins the final step.
                if releaseAfterWindow {
                    releaseAfterWindow = false
                    if !allowed {
                        await lifecycle.releaseMemory()
                        if isForeground || windowIsOpen { continue }
                    }
                }
                transition = nil
                return
            }
        }
        return completion
    }
}
