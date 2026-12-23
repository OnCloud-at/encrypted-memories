import Observation
import PhotosCore

/// Reads the photos of the open smart collection. The library grid shows them, so library changes and Trash need nothing
/// here.
@MainActor
@Observable
public final class SmartCollectionModel {
    public private(set) var content: SmartCollectionContent = .loading

    /// One read costs one pass over the stored results of the library, so a running analysis is read at this pace.
    public static let refreshInterval: Duration = .seconds(10)

    @ObservationIgnored private var id: SmartCollectionID?
    @ObservationIgnored private let read: @MainActor (SmartCollectionID) async throws -> SmartCollectionContent
    @ObservationIgnored private let sleep: @MainActor (Duration) async -> Void

    /// `read` asks the running Smart Search session (`MLSmartSearchLifecycle.smartCollectionContent`).
    public init(
        read: @escaping @MainActor (SmartCollectionID) async throws -> SmartCollectionContent,
        sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.read = read
        self.sleep = sleep
    }

    /// Keeps `content` current while the collection is on screen. It ends when the analysis is complete or the task is
    /// cancelled, so nothing runs for a collection that is closed or finished.
    public func follow(_ id: SmartCollectionID) async {
        if self.id != id {
            self.id = id
            content = .loading
        }
        while !Task.isCancelled {
            let next: SmartCollectionContent
            do {
                let answer = try await read(id)
                // A session that starts again knows nothing yet; what is on screen stays.
                next = answer == .loading ? content : answer
            } catch {
                // Photos on screen stay, too; the next read tries again.
                if case .photos(let uids, _) = content, !uids.isEmpty { next = content } else { next = .failed }
            }
            guard !Task.isCancelled, self.id == id else { return }
            if content != next { content = next }
            if case .photos(_, isComplete: true) = next { return }
            await sleep(Self.refreshInterval)
        }
    }
}
