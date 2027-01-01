import Foundation

/// Resolves package-local String Catalog keys through `Bundle.module`.
///
/// Use this facade for package UI so lookups do not fall back to `Bundle.main`.
public enum L10n {
    /// Resolves `key` (a stable catalog key, optionally with interpolated arguments) against the
    /// package String Catalog. Interpolated values become `%@`/`%lld` format arguments and drive
    /// plural selection where the catalog entry defines plural variations.
    ///
    /// - Parameters:
    ///   - key: A `String.LocalizationValue` built from a stable catalog key. Interpolation is allowed
    ///          (`"key \(value)"`) and is captured as format arguments.
    ///   - comment: Optional translator note. Catalog comments are authored in the `.xcstrings` file,
    ///              so this is rarely needed at the call site.
    /// - Returns: The localized string for the app's effective language, falling back to English.
    public static func string(_ key: String.LocalizationValue, comment: StaticString? = nil) -> String {
        String(localized: key, bundle: .module, comment: comment)
    }

    /// Resolves an app-reviewed catalog key selected from runtime metadata.
    public static func string(dynamicKey key: String) -> String {
        Bundle.module.localizedString(forKey: key, value: key, table: nil)
    }

    /// Freeze the title alongside the request. A missing item cannot prove the whole selection is photos.
    /// Names the cloud photos of a selection. Photos without a backup only leave the backup.
    public static func deleteTitle(items: [PhotoItem], uids: Set<PhotoUID>? = nil) -> String {
        let count = LocalPendingSplit(uids ?? Set(items.map(\.uid))).remote.count
        guard count > 0 else { return string("pending.remove_from_backup") }
        let items = items.filter { !$0.uid.isLocalPending }
        if count == 1, items.first?.isVideo == true { return string("trash.delete_video") }
        if items.count == count, items.allSatisfy({ $0.mediaType.hasPrefix("image/") }) {
            return count == 1 ? string("trash.delete_one") : string("trash.delete_other \(count)")
        }
        return count == 1 ? string("trash.delete_item") : string("trash.delete_items \(count)")
    }

    public static func deleteSelectionLabel(count: Int) -> String {
        count == 1 ? string("selection.delete_one") : string("selection.delete_other \(count)")
    }

    public static func deleteMessage(_ selection: LocalPendingSplit) -> String? {
        guard !selection.remote.isEmpty else { return nil }
        let cloud = selection.remote.count == 1 ? string("trash.message_one") : string("trash.message_other")
        guard !selection.local.isEmpty else { return cloud }
        return cloud + "\n" + string("pending.remove_from_backup") + ": \(selection.local.count)"
    }

    /// Shared selection-toolbar copy so every native shell uses the same pluralization and prompt.
    public static func selectionCenterText(selectedCount: Int) -> String {
        switch max(0, selectedCount) {
        case 0: string("selection.select_items")
        case let count: string("selection.count_selected \(count)")
        }
    }

    public static func photoCount(_ count: Int) -> String {
        string("albums.photo_count \(count)")
    }

    /// Shared file-size formatting for settings, viewers, and model-download presentation.
    public static func fileSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// The one shared "x of y" count fragment of every progress count text, e.g. "4 of 10" /
    /// "4 von 10". Count texts compose this fragment into their phrase, e.g.
    /// `string("counts.backed_up \(ofTotal(4, of: 10))")`, so the numbers render in one style
    /// everywhere and a translation can reorder them in one place.
    public static func ofTotal(_ count: Int, of total: Int) -> String {
        string("counts.of_total \(count) \(total)")
    }

    /// The bundle backing the package String Catalog.
    public static var resourceBundle: Bundle { .module }
}
