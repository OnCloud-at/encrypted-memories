import Foundation
import PhotosCore
import UploadCore

/// Where a backup controller reads its runtime signals: the current throttle inputs and a stream that fires when
/// they may have changed. Production uses the one shared Apple runtime state for every backup upload flow, including
/// the Mac folder backup; tests inject both. The policy stays in Core; this adapter only translates public OS state
/// and the mobile-data setting into its platform-neutral input.
public struct BackupRuntimeSignalSource: Sendable {
    public var current: @Sendable () -> BackupThrottleInputs
    public var updates: @Sendable () -> AsyncStream<LibraryRuntimeSnapshot>

    public init(
        current: @escaping @Sendable () -> BackupThrottleInputs,
        updates: @escaping @Sendable () -> AsyncStream<LibraryRuntimeSnapshot>
    ) {
        self.current = current
        self.updates = updates
    }

    public static let apple = observing(runtime: .shared, defaults: .standard)

    /// The network of `runtime` and the saved "Use Cellular Data" setting in `defaults`.
    static func observing(runtime: LibraryRuntimeState, defaults: UserDefaults) -> BackupRuntimeSignalSource {
        let setting = MobileDataSetting(defaults: defaults)
        return BackupRuntimeSignalSource(
            current: {
                BackupThrottleInputs(runtime: runtime.snapshot(), usesMobileData: setting.isEnabled)
            },
            updates: { setting.updates(of: runtime) }
        )
    }
}
