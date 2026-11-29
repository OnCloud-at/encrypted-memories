import Foundation

/// Where the On This Day widget keeps its sealed copies. The iOS app writes them, its widget extension reads them, and
/// the local-data purge and the sign-out Keychain purge remove them.
public enum OnThisDayWidgetLocation {
    /// The App Group of the iOS app and its widget extension. It is also the Keychain access group of the widget key:
    /// Apple accepts an app group name as an access group, and an app group is never the default group of new items.
    public static let appGroupIdentifier = "group.at.oncloud.encryptedmemories"
    /// The Keychain service of the widget key. The sign-out Keychain purge removes every item of this service.
    public static let keychainService = "at.oncloud.encryptedmemories.widget"
    /// The kinds of the On This Day widgets: the Home Screen photo widget and the Lock Screen widget. The app reloads
    /// both after each write and each delete.
    public static let widgetKind = "at.oncloud.encryptedmemories.onthisday"
    public static let lockScreenWidgetKind = "at.oncloud.encryptedmemories.onthisday.lockscreen"
    public static let widgetKinds = [widgetKind, lockScreenWidgetKind]
    /// The folder of the sealed files inside the App Group container.
    public static let folderName = "OnThisDayWidget"

    /// The widget folder, or nil when this process has no App Group container. Only the iOS app and its widget have
    /// one; the macOS app never touches a group container, so its local-data purge never depends on one.
    public static func folder(fileManager: FileManager = .default) -> URL? {
        #if os(iOS)
            fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
                .appendingPathComponent(folderName, isDirectory: true)
        #else
            nil
        #endif
    }
}
