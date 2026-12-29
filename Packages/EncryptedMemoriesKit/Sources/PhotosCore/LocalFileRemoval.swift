import Foundation

/// Remove local entries and report whether all requested paths are gone.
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

    /// Remove direct children of a real directory, leaving each excluded name in place.
    static func removeContents(of directory: URL, keeping names: Set<String>) -> Bool {
        let fileManager = FileManager.default
        do {
            switch try LocalPurgeItemState.read(at: directory) {
            case .missing: return true
            case .other: return false
            case .directory: break
            }
            var removedAll = true
            for entry in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where !names.contains(entry.lastPathComponent) {
                if !removeIfPresent(entry, fileManager: fileManager) { removedAll = false }
            }
            return removedAll
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return true
        } catch {
            return false
        }
    }
}
