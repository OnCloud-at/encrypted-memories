import Foundation

/// How the app writes a file that a locked device reads after its first unlock since a restart, and how it keeps a
/// file out of device backups. One place for every store that needs either.
public enum DeviceFileWriting {
    /// Atomic and, on iOS, readable after the first unlock since a restart, also while the device is locked.
    public static var afterFirstUnlockOptions: Data.WritingOptions {
        #if os(iOS)
            [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
            [.atomic]
        #endif
    }

    /// Marks the item itself as excluded from backups. The mark belongs to the item: a file in an excluded folder also
    /// reports itself as excluded, but loses that when it moves.
    public static func excludeFromBackup(_ url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = url
        try url.setResourceValues(values)
    }
}
