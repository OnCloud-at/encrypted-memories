import Foundation

/// Shared account paths for Smart Search and the signed-in Drive scope recovery.
package enum SmartSearchLocalFiles {
    package static let productionDirectory = "SmartSearch"
    package static let previewDirectory = "SmartSearch-MLPreview"
    package static let faceDatabase = "ml-face-index-v1.sqlite"
    package static let stateFile = "state.json"
    static let roots: Set<String> = [productionDirectory, previewDirectory]
    private static let retained: Set<String> = [
        stateFile, faceDatabase, faceDatabase + "-wal", faceDatabase + "-shm", faceDatabase + "-journal",
    ]

    /// Keep the closed People store and the existing Smart Search journal in place.
    static func purgeDerivedData(in accountDirectory: URL) -> Bool {
        var success = true
        for name in roots {
            let directory = accountDirectory.appendingPathComponent(name, isDirectory: true)
            if (try? LocalFileRemoval.removeContents(of: directory, keeping: retained)) == nil { success = false }
        }
        return success
    }
}
