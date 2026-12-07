#if os(macOS)
    import AppKit
    import PhotosCore
    import XCTest

    @testable import LibraryRuntimeAppleAdapter

    final class DragOutCleanupInstallTests: XCTestCase {
        private func makeTemporaryDirectory() throws -> URL {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("DragOutCleanupInstallTests", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }

        private func leaveSession(in temporaryDirectory: URL) throws -> URL {
            let session = DragOutStager.sharedStagingDirectory(temporaryDirectory: temporaryDirectory)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
            try Data("plaintext".utf8).write(to: session.appendingPathComponent("IMG_0001.HEIC"))
            return session
        }

        func testTheLaunchRemovesTheSessionsThatAnEarlierRunLeftBehind() async throws {
            let temporary = try makeTemporaryDirectory()
            let leftover = try leaveSession(in: temporary)
            let center = NotificationCenter()

            let token = AppleLibraryRuntimeAdapter.installDragOutCleanup(center: center, temporaryDirectory: temporary)
            defer { token.map(center.removeObserver) }

            for _ in 0..<400 where FileManager.default.fileExists(atPath: leftover.path) {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        }

        func testQuittingTheMacAppEndsTheSessionsOfTheRun() async throws {
            let temporary = try makeTemporaryDirectory()
            let center = NotificationCenter()
            let token = AppleLibraryRuntimeAdapter.installDragOutCleanup(center: center, temporaryDirectory: temporary)
            defer { token.map(center.removeObserver) }
            // A drag of this run, still inside its delivery grace when the person quits: its stager owns the session, so
            // only the end of all sessions removes it, never the sweep of abandoned ones.
            let session = DragOutStager.sharedStagingDirectory(temporaryDirectory: temporary)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let stager = DragOutStager(
                fileProvider: PlaintextFileProvider(), stagingDirectory: session, safetyMarginBytes: 0,
                removeLocationWhenSharing: { false })
            let item = PhotoItem(
                uid: PhotoUID(volumeID: "quit", nodeID: "node-1"), captureTime: Date(), mediaType: "image/jpeg")
            _ = await stager.beginPrefetch(items: [item])
            let staged = try await stager.awaitStaged(uid: item.uid).get()

            center.post(name: NSApplication.willTerminateNotification, object: nil)

            XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: session.path))
            await stager.finishAndCleanup()
        }
    }

    private struct PlaintextFileProvider: OriginalFileProvider {
        func writeOriginal(
            for uid: PhotoUID, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void
        ) async throws {
            try Data("plaintext".utf8).write(to: destination)
        }
    }
#endif
