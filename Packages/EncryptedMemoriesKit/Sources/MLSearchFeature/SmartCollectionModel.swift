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
        /// Grows with every step of the analysis.
        var revision: @MainActor () -> UInt64?
        var isPaused: @MainActor () -> Bool
        var read: @MainActor (SmartCollectionID) async throws -> SmartCollectionContent
    }

    private var shown: ShownSmartCollection?
    /// The step before the last answer; nil after a read without one, so the next read tries again.
    @ObservationIgnored private var answeredRevision: UInt64?
    @ObservationIgnored private let sleep: @MainActor (Duration) async -> Void

    public convenience init() {
        self.init { try? await Task.sleep(for: $0) }
    }

    init(sleep: @escaping @MainActor (Duration) async -> Void) {
        self.sleep = sleep
    }

    /// The open collection. One that was not read yet is loading; it never shows the photos of another collection.
    public func collection(_ id: SmartCollectionID) -> ShownSmartCollection {
        if let shown, shown.route.smartCollection == id { return shown }
        return ShownSmartCollection(id: id, content: .loading)
    }

    /// Keeps the collection current until the task is cancelled. It reads again only after Smart Search reported, so a
    /// finished analysis costs nothing. Without a collection it forgets the last one.
    public func follow(
        _ id: SmartCollectionID?, in search: @autoclosure @escaping @MainActor () -> MLSmartSearchController?
    ) async {
        await follow(id, in: Self.source(search))
    }

    /// Reads the collection once, for Retry.
    public func refresh(
        _ id: SmartCollectionID, in search: @autoclosure @escaping @MainActor () -> MLSmartSearchController?
    ) async {
        if shown?.route.smartCollection == id, shown?.content == .failed {
            shown = ShownSmartCollection(id: id, content: .loading)
        }
        await refresh(id, in: Self.source(search))
    }

    private static func source(_ search: @escaping @MainActor () -> MLSmartSearchController?) -> Source {
        Source(
            revision: { search()?.snapshotRevision },
            isPaused: {
                if case .waiting = search()?.snapshot.indexingState { true } else { false }
            },
            read: { try await search()?.lifecycleActor.smartCollectionContent(for: $0) ?? .loading })
    }

    func follow(_ id: SmartCollectionID?, in source: Source) async {
        shown = id.map(collection)
        guard let id else { return }
        while !Task.isCancelled {
            await refresh(id, in: source)
            repeat {
                await sleep(Self.refreshInterval)
            } while !Task.isCancelled && source.revision() == answeredRevision
        }
    }

    func refresh(_ id: SmartCollectionID, in source: Source) async {
        let revision = source.revision()
        let isPaused = source.isPaused()
        let answer: SmartCollectionContent
        do {
            answer = try await source.read(id)
        } catch {
            answer = .failed
        }
        // A read that a switch or a close overtook says nothing about the collection on screen.
        guard !Task.isCancelled, shown?.route.smartCollection == id else { return }
        let current = collection(id)
        let next: SmartCollectionContent
        switch answer {
        case .photos: next = answer
        case .loading, .failed:
            if let photos = current.photos, answer == .loading || !photos.isEmpty {
                next = .photos(photos, isComplete: false)
            } else {
                next = answer
            }
        }
        if case .photos = answer { answeredRevision = revision } else { answeredRevision = nil }
        let result = ShownSmartCollection(id: id, content: next, isPaused: isPaused)
        if shown != result { shown = result }
    }
}
