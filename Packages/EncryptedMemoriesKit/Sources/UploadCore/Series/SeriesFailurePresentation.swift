import Foundation
import PhotosCore

/// The reason and available action of a failed "Keep Only Favorites" attempt.
public struct SeriesFailurePresentation: Equatable, Sendable {
    public let message: String
    public let canRetry: Bool

    public init(error: any Error) {
        if let failure = error as? SeriesDissolutionError {
            message = failure.errorDescription ?? ""
            canRetry = failure == .copyNotConfirmed
        } else {
            let cause = (error as? any FailureClassifiable)?.failureCause ?? .unknown
            let policy = FailurePolicy.resolve(cause, situation: .awaitedByPerson, safety: .mutation)
            canRetry = policy.retry == .afterReconciliation
            message = canRetry ? "" : (error as? LocalizedError)?.errorDescription ?? ""
        }
    }
}
