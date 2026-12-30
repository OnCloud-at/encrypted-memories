/// Progress in units for an OS progress surface, such as the system card of a continued processing task and the catalog
/// scan. It is never shown as a count of photos.
public struct BackupExecutionProgress: Sendable, Equatable {
    public let completedUnitCount: Int64
    public let totalUnitCount: Int64

    public init(completedUnitCount: Int64, totalUnitCount: Int64) {
        self.totalUnitCount = max(0, totalUnitCount)
        self.completedUnitCount = min(max(0, completedUnitCount), self.totalUnitCount)
    }
}

/// What the system card of a continued processing task shows.
public struct ContinuedTaskCard: Sendable, Equatable {
    public let progress: BackupExecutionProgress
    public let title: String
    public let subtitle: String

    public init(progress: BackupExecutionProgress, title: String, subtitle: String) {
        self.progress = progress
        self.title = title
        self.subtitle = subtitle
    }
}

/// The work of one continued processing task. The platform adapter owns only the OS task.
@MainActor
public protocol ContinuedTaskSession: AnyObject {
    /// Runs the task to its one end and reports it.
    func run() async
    /// The OS expired the task, or the person stopped it on the system card. The app cannot tell which.
    func expire()
}
