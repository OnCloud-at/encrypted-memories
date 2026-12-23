import MLSearchCore
import Observation
import PhotosCore

/// Reads the photos of the open smart collection. The library grid shows them, so library changes and Trash need nothing
/// here.
@MainActor
@Observable
public final class SmartCollectionModel {
    /// One read costs one pass over the stored results of the library, so an open collection reads at most this often.
    public static let refreshInterval: Duration = .seconds(10)

    /// What the model needs from Smart Search.
    struct Source {
        /// Changes with every step of the analysis.
        var state: @MainActor () -> MLSmartSearchIndexingState?
        var read: @MainActor (SmartCollectionID) async throws -> SmartCollectionContent
    }

    private var shown: ShownSmartCollection?
    /// The state of the analysis before the last answer; nil after a read without one, so the next read tries again.
    @ObservationIgnored private var answeredState: MLSmartSearchIndexingState?
    @ObservationIgnored private let sleep: @MainActor (Duration) async -> Void

    public convenience init() {
        self.init { try? await Task.sleep(for: $0) }
    }

    init(sleep: @escaping @MainActor (Duration) async -> Void) {
        self.sleep = sleep
    }

    /// The open collection. One that was not read yet is loading; it never shows the photos of another collection.
    public func collection(_ id: SmartCollectionID) -> ShownSmartCollection {
        if let shown, shown.id == id { return shown }
        return ShownSmartCollection(id: id, content: .loading)
    }

    /// Keeps the collection current until the task is cancelled. It reads again only after the analysis moved, so a
    /// finished or paused analysis costs nothing. Without a collection it forgets the last one.
    public func follow(
        _ id: SmartCollectionID?, in search: @autoclosure @escaping @MainActor () -> MLSmartSearchController?
    ) async {
        await follow(id, in: Self.source(search))
    }

    /// Reads the collection once, for Retry.
    public func refresh(
        _ id: SmartCollectionID, in search: @autoclosure @escaping @MainActor () -> MLSmartSearchController?
    ) async {
        await refresh(id, in: Self.source(search))
    }

    private static func source(_ search: @escaping @MainActor () -> MLSmartSearchController?) -> Source {
        Source(
            state: { search()?.snapshot.indexingState },
            read: { try await search()?.lifecycleActor.smartCollectionContent(for: $0) ?? .loading })
    }

    func follow(_ id: SmartCollectionID?, in source: Source) async {
        shown = id.map(collection)
        guard let id else { return }
        while !Task.isCancelled {
            await refresh(id, in: source)
            repeat { await sleep(Self.refreshInterval) } while !Task.isCancelled && source.state() == answeredState
        }
    }

    func refresh(_ id: SmartCollectionID, in source: Source) async {
        let state = source.state()
        let next: SmartCollectionContent
        do {
            let answer = try await source.read(id)
            // A session that starts again knows nothing yet; what is on screen stays.
            next = answer == .loading ? collection(id).content : answer
            answeredState = answer == .loading ? nil : state
        } catch {
            answeredState = nil
            // Photos on screen stay, too.
            next = collection(id).photos?.isEmpty == false ? collection(id).content : .failed
        }
        guard !Task.isCancelled, shown?.id == id, shown?.content != next else { return }
        shown = ShownSmartCollection(id: id, content: next)
    }
}
