import Foundation

/// Holds one runtime activity only while its owner really uses it in an active scene. Automatic backup and indexing
/// yield to a registered activity, so a paused or finished video, or a search left behind in a window that is not
/// active, must not keep it registered. The host reports the use and the scene state; this type decides once for
/// every platform.
@MainActor
public final class LibraryRuntimeActivityHold {
    private let activity: LibraryRuntimeActivity
    private let runtimeState: LibraryRuntimeState
    private var registration: LibraryRuntimeActivityRegistration?

    public init(_ activity: LibraryRuntimeActivity, runtimeState: LibraryRuntimeState = .shared) {
        self.activity = activity
        self.runtimeState = runtimeState
    }

    /// True while the activity is registered and still counts for the current account generation.
    public var isHeld: Bool { registration?.isActive == true }

    /// Registers the activity while it is in use in an active scene and ends it otherwise. A registration that an
    /// account change retired is renewed.
    public func update(isInUse: Bool, sceneIsActive: Bool) {
        guard isInUse, sceneIsActive else {
            end()
            return
        }
        guard !isHeld else { return }
        registration?.end()
        registration = runtimeState.beginActivity(activity)
    }

    /// Search is in use while the search is shown and its field holds more than white space.
    public func updateSearch(text: String, isShown: Bool, sceneIsActive: Bool) {
        update(
            isInUse: isShown && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            sceneIsActive: sceneIsActive)
    }

    public func end() {
        registration?.end()
        registration = nil
    }
}
