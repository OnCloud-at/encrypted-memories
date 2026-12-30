import Foundation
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
    private let mergeID: UUID
    private let settlementWait: @Sendable () async -> Void
    private let report: @MainActor (ContinuedTaskCard) -> Void
    private var watch: Task<Void, Never>?

    public init(
        model: ExactDuplicatesModel, completion: BackgroundWindowCompletion,
        settlementWait: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: ExactDuplicatesContinuedMerge.settlementWaitAfterExpiry)
        },
        report: @escaping @MainActor (ContinuedTaskCard) -> Void
    ) {
        self.model = model
        self.completion = completion
        mergeID = model.mergeID
        self.settlementWait = settlementWait
        self.report = report
    }

    public func run() async {
        guard !completion.didExpire, mergeID == model.mergeID else { return await completion.finish(.failed) {} }
        if model.isMergingAll {
            model.continuesInBackground = true
            model.resumeMerging()
        }
        let watch = Task { [model, mergeID, report] in
            let lines = Observations.untilFinished {
                model.mergeID == mergeID && model.isMergingAll ? .next(model.mergeProgressLine) : .finish
            }
            for await case let line? in lines {
                let subtitle = line.detail ?? Self.preparingSubtitle
                report(Self.card(min(0.99, line.fraction ?? 0), title: line.title, subtitle: subtitle))
            }
        }
        self.watch = watch
        await watch.value
        let current = model.mergeID == mergeID
        if current {
            model.continuesInBackground = false
            if let result = model.mergeResult {
                let fraction = model.mergeAllReachedItsEnd ? 1 : min(0.99, model.mergeAllFraction)
                report(Self.card(fraction, title: result.title, subtitle: result.message))
            }
        }
        await completion.finish(
            .afterWork(didExpire: completion.didExpire, didComplete: current && model.mergeAllReachedItsEnd)
        ) {}
    }

    /// The system card belongs only to the action that submitted it, even after the app comes to the front.
    public func expire() {
        completion.markExpired()
        guard model.mergeID == mergeID, model.isMergingAll else { return }
        model.stopMergeAll()
        Task {
            await settlementWait()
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
