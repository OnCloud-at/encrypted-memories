import Foundation

/// The one pending debounced commit of a search field. A newer commit, a structured commit that replaces it and
/// leaving the screen cancel it, so a late text commit never overwrites a result set that was committed after it.
@MainActor
public final class SearchCommitDebounce {
    private var task: Task<Void, Never>?
    private let sleep: @Sendable (Duration) async throws -> Void

    public init(sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    /// Cancels pending text when the field returns to its selected suggestion.
    public func shouldCommitFieldEdit(
        _ text: String, committedText: String, selectedSuggestionOwnsText: Bool
    ) -> Bool {
        guard selectedSuggestionOwnsText, committedText == text else { return true }
        cancel()
        return false
    }

    /// Runs `action` after `delay`, unless a newer `schedule` or `cancel` comes first.
    public func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) {
        task?.cancel()
        let sleep = sleep
        task = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.task = nil
            action()
        }
    }

    /// Drops the pending commit. It never runs afterwards.
    public func cancel() {
        task?.cancel()
        task = nil
    }

    /// A waiting commit can still be running its sleep, so tests wait for it through this handle.
    var pending: Task<Void, Never>? { task }
}
