import Foundation

/// Removal of one local file or directory with a result that tells "gone" from "still there".
public enum LocalFileRemoval {
    /// True when the item is gone afterwards: removed now, or never there. False for every other failure, for example a
    /// busy file or a missing permission. `fileExists` is no proof of absence (it is also false for an unreadable
    /// parent), so only the missing-file error counts.
    public static func removeIfPresent(_ url: URL, fileManager: FileManager = .default) -> Bool {
        do {
            try fileManager.removeItem(at: url)
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return true
        } catch {
            return false
        }
    }
}
