import Observation
import PhotosCore

/// Carries Merge All for one continued processing task (#1991). The platform adapter owns only the OS task. The merge
/// itself, with every proof before a write, stays with `ExactDuplicatesModel` and its finder; this session keeps it from
/// pausing in the background, shows its progress and stops it.
@MainActor
public final class ExactDuplicatesContinuedMerge: ContinuedTaskSession {
    /// The longest wait for the running group after an expiry. The journal of the merge covers a group that the system
    /// interrupts.
    public static let settlementWaitAfterExpiry: Duration = .seconds(5)
    /// The subtitle until the first group merges; the request shows it before the task runs.
    public static var preparingSubtitle: String { L10n.string("upload.state_preparing") }
    public static var title: String { L10n.string("duplicates.merging_title") }
    /// Whole percents, as the merge reports them.
    private static let scale: Int64 = 100

    private let model: ExactDuplicatesModel
    private let completion: BackgroundWindowCompletion
    private let isAppOpen: @MainActor () -> Bool
    private let settlementWait: @Sendable () async -> Void
    private let report: @MainActor (ContinuedTaskCard) -> Void
    private var watch: Task<Void, Never>?

    public init(
        model: ExactDuplicatesModel, completion: BackgroundWindowCompletion, isAppOpen: @escaping @MainActor () -> Bool,
        settlementWait: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: ExactDuplicatesContinuedMerge.settlementWaitAfterExpiry)
        },
        report: @escaping @MainActor (ContinuedTaskCard) -> Void
    ) {
        self.model = model
        self.completion = completion
        self.isAppOpen = isAppOpen
        self.settlementWait = settlementWait
        self.report = report
    }

    public func run() async {
        model.continuesInBackground = true
        // The app can reach the background, and pause the merge, before the task starts.
        model.resumeMerging()
        let watch = Task { [model, report] in
            // A confirmation of keep suggestions counts its result after the last group.
            let lines = Observations.untilFinished {
                model.isMergingAll || model.isConfirmingKeepSuggestions ? .next(model.mergeProgressLine) : .finish
            }
            for await case let line? in lines {
                report(
                    Self.card(line.fraction ?? 0, title: line.title, subtitle: line.detail ?? Self.preparingSubtitle))
            }
        }
        self.watch = watch
        await watch.value
        model.continuesInBackground = false
        if let result = model.mergeResult {
            let done = model.mergeAllReachedItsEnd ? 1 : 0.0
            report(Self.card(done, title: result.title, subtitle: result.message))
        }
        await completion.finish(
            .afterWork(didExpire: completion.didExpire, didComplete: model.mergeAllReachedItsEnd)
        ) {}
    }

    /// A merge that the person watches in the open app goes on without the task. Otherwise it stops as with Stop: a
    /// merge that moves photos must not go on by itself after the person stopped it on the card.
    public func expire() {
        completion.markExpired()
        Task {
            if !isAppOpen() {
                model.stopMergeAll()
                await settlementWait()
            }
            watch?.cancel()
        }
    }

    private static func card(_ fraction: Double, title: String, subtitle: String) -> ContinuedTaskCard {
        ContinuedTaskCard(
            progress: BackupExecutionProgress(
                completedUnitCount: Int64(fraction * Double(scale)), totalUnitCount: scale),
            title: title, subtitle: subtitle)
    }
}
