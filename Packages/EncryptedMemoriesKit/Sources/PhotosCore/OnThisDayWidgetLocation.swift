import Foundation

/// Where the On This Day widget keeps its sealed copies. The app writes them, its widget extension reads them, and the
/// local-data purge and the sign-out Keychain purge remove them.
public enum OnThisDayWidgetLocation {
    /// The App Group of the app and its widget extension, on iOS and on macOS. It is also the Keychain access group of
    /// the widget key: Apple accepts an app group name as an access group, and an app group is never the default group
    /// of new items.
    public static let appGroupIdentifier = "group.at.oncloud.encryptedmemories"
    /// The Keychain service of the widget key. The sign-out Keychain purge removes every item of this service.
    public static let keychainService = "at.oncloud.encryptedmemories.widget"
    /// The kinds of the On This Day widgets: the photo widget and the Lock Screen widget, which only iOS has. The app
    /// reloads both after each write and each delete.
    public static let widgetKind = "at.oncloud.encryptedmemories.onthisday"
    public static let lockScreenWidgetKind = "at.oncloud.encryptedmemories.onthisday.lockscreen"
    public static let widgetKinds = [widgetKind, lockScreenWidgetKind]
    /// The folder of the sealed files inside the App Group container.
    public static let folderName = "OnThisDayWidget"

    /// The account that the folder was written for, as a hash. The app sets it before it writes the first file and
    /// removes it after a delete that left no file; the sign-out keeps it through the wipe of the preferences until
    /// its purge ran. So it is present whenever a folder can exist.
    public static let ownerDefaultsKey = "EncryptedMemories.onThisDayWidgetOwner"

    private static let ownerMarkLock = NSLock()

    /// Sets the owner mark. A sign-out that wipes the preferences at the same time keeps it (`keepingOwnerMark`).
    public static func setOwnerMark(_ owner: String, defaults: UserDefaults) {
        ownerMarkLock.withLock { defaults.set(owner, forKey: ownerDefaultsKey) }
    }

    /// Runs `wipe`, which may remove the whole preferences domain, and puts back the owner mark that was set before.
    /// A mark that another thread sets meanwhile waits until the end, so the wipe never loses it.
    public static func keepingOwnerMark(defaults: UserDefaults, _ wipe: () -> Void) {
        ownerMarkLock.withLock {
            let owner = defaults.string(forKey: ownerDefaultsKey)
            #if DEBUG
                afterOwnerMarkReadForTesting?()
            #endif
            wipe()
            if let owner { defaults.set(owner, forKey: ownerDefaultsKey) }
        }
    }

    #if DEBUG
        /// Runs between the read of the owner mark and the wipe, so a test can set a mark there.
        nonisolated(unsafe) static var afterOwnerMarkReadForTesting: (() -> Void)?
    #endif

    /// The widget folder in the App Group container, or nil when the system finds no container. On iOS that is a
    /// process without the App Group. On macOS the system returns a URL also for a process without it, and the access
    /// fails later.
    public static func folder(fileManager: FileManager = .default) -> URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
            .appendingPathComponent(folderName, isDirectory: true)
    }

    /// The widget folder while the app may have written one (`ownerDefaultsKey` is present), otherwise nil without
    /// looking up the container. A delete or a purge reaches into the group container only then: macOS asks the person
    /// before a process whose App Group no profile authorises opens the container, and the app has no reason to open it
    /// while nothing was written.
    public static func writtenFolder(
        defaults: UserDefaults = .standard, folder: () -> URL? = { OnThisDayWidgetLocation.folder() }
    ) -> URL? {
        defaults.string(forKey: ownerDefaultsKey) == nil ? nil : folder()
    }
}
