import Foundation

/// The saved "Use Cellular Data" setting of one `UserDefaults`, read and observed in one place. The backup and the
/// thumbnail crawl follow it: with the setting off, neither runs on cellular data or Personal Hotspot.
/// `UserDefaults` is thread-safe; Foundation does not mark it `Sendable`.
public struct MobileDataSetting: @unchecked Sendable {
    public let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var isEnabled: Bool { BackupMobileDataPolicy.isEnabled(defaults: defaults) }

    /// The runtime updates of `runtime`, plus its current snapshot each time the saved setting changes. The settings
    /// toggle writes the preference in this process, which posts `UserDefaults.didChangeNotification`.
    public func updates(of runtime: LibraryRuntimeState) -> AsyncStream<LibraryRuntimeSnapshot> {
        let defaults = defaults
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let setting = MobileDataSettingObserver(defaults: defaults) {
                continuation.yield(runtime.snapshot())
            }
            let runtimeUpdates = runtime.updates()
            let forward = Task {
                for await snapshot in runtimeUpdates { continuation.yield(snapshot) }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                forward.cancel()
                setting.cancel()
            }
        }
    }
}

/// Calls `onChange` when the saved mobile-data setting of `defaults` changes value. Other settings are ignored.
private final class MobileDataSettingObserver: @unchecked Sendable {
    private let defaults: UserDefaults
    private let onChange: @Sendable () -> Void
    private let lock = NSLock()
    private var lastValue: Bool
    private var isActive = true
    private var token: (any NSObjectProtocol)?

    init(defaults: UserDefaults, onChange: @escaping @Sendable () -> Void) {
        self.defaults = defaults
        self.onChange = onChange
        lastValue = BackupMobileDataPolicy.isEnabled(defaults: defaults)
        // The notification names no key and posts on the writing thread; only a changed value counts.
        let token = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.settingsDidChange()
        }
        lock.withLock { self.token = token }
        // A write between the first read and the registration is not lost.
        settingsDidChange()
    }

    private func settingsDidChange() {
        // Reading under the lock keeps concurrent writers from leaving an older value behind.
        let changed = lock.withLock {
            let value = BackupMobileDataPolicy.isEnabled(defaults: defaults)
            guard isActive, value != lastValue else { return false }
            lastValue = value
            return true
        }
        if changed { onChange() }
    }

    func cancel() {
        let removed = lock.withLock {
            isActive = false
            let current = token
            token = nil
            return current
        }
        if let removed { NotificationCenter.default.removeObserver(removed) }
    }

    deinit { cancel() }
}
