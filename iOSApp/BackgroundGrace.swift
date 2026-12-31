import UIKit

/// One short background grace of iOS: it keeps the app running while work that began in the foreground reaches its end
/// or its next saved boundary. It is no window: nothing new starts under it.
@MainActor
final class BackgroundGrace {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var generation: UUID?
    private var observation: Task<Void, Never>?
    private let beginTask: (@escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    private let endTask: (UIBackgroundTaskIdentifier) -> Void

    var isHolding: Bool { generation != nil }

    init(
        beginTask: @escaping (@escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier,
        endTask: @escaping (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
    ) {
        self.beginTask = beginTask
        self.endTask = endTask
    }

    convenience init(name: String) {
        self.init(beginTask: { UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: $0) })
    }

    /// Begins the grace unless it is held already. Ask before the app is in the background: iOS can refuse a late
    /// request. A refused request can still report its expiry; `onExpiry` stays current until `end()` or a new request.
    func begin(onExpiry: @escaping @MainActor () -> Void = {}) {
        guard identifier == .invalid else { return }
        let generation = UUID()
        self.generation = generation
        identifier = beginTask { [weak self] in
            guard let self, self.generation == generation else { return }
            onExpiry()
            if self.generation == generation { end() }
        }
    }

    /// Holds the app until `work` returned.
    func hold(until work: @escaping @MainActor () async -> Void) {
        guard observation == nil else { return }
        begin()
        let held = generation
        observation = Task { [weak self] in
            await work()
            if let self, generation == held, !Task.isCancelled { end() }
        }
    }

    func end() {
        observation?.cancel()
        observation = nil
        generation = nil
        guard identifier != .invalid else { return }
        endTask(identifier)
        identifier = .invalid
    }
}
