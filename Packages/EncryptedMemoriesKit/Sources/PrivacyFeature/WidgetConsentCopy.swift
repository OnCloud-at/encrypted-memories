import PhotosCore

/// The texts under the Widgets switch: widgets show photos also while the app is locked, their small copies are stored
/// on this device outside the end-to-end encryption of the library, and, while App Lock is on, that widgets keep
/// showing their photos.
public enum WidgetConsentCopy {
    public static func footer(appLockEnabled: Bool) -> [String] {
        var lines = [L10n.string("settings.privacy_widgets_footer")]
        if appLockEnabled { lines.append(L10n.string("settings.privacy_widgets_app_lock")) }
        return lines
    }
}
