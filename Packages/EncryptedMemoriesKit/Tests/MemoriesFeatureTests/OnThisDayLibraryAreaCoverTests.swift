#if os(macOS)
    import AppKit
    import DesignSystemCore
    import Foundation
    import GridCore
    import MediaByteCache
    import MediaFeedCore
    import PhotosCore
    import SwiftUI
    import Testing
    import TimelineCore

    @testable import MemoriesFeature

    /// The one input that stops inline playback: what the host presents over the library, joined with the app lock and
    /// the privacy cover. The area hands it to the model it shows, also to a new model at once.
    @MainActor
    @Suite(.serialized) struct OnThisDayLibraryAreaCoverTests {
        @Test func theAreaHandsTheCoverToItsModelAlsoToANewModel() throws {
            let fixture = try Fixture()
            defer { fixture.close() }
            let first = fixture.makeModel()

            fixture.show(Harness(model: first, presentation: true, protected: false, fixture: fixture))
            #expect(fixture.settles { first.isLibraryCovered })

            fixture.show(Harness(model: first, presentation: false, protected: false, fixture: fixture))
            #expect(fixture.settles { !first.isLibraryCovered })

            // The app lock or the privacy cover hides the library, too.
            fixture.show(Harness(model: first, presentation: false, protected: true, fixture: fixture))
            #expect(fixture.settles { first.isLibraryCovered })

            // Another account's model takes the state that holds now, before anything else changes.
            let second = fixture.makeModel()
            fixture.show(Harness(model: second, presentation: false, protected: true, fixture: fixture))
            #expect(fixture.settles { second.isLibraryCovered })
        }

        // MARK: Fixture

        private struct Harness: View {
            let model: OnThisDayModel
            let presentation: Bool
            let protected: Bool
            let fixture: Fixture

            var body: some View {
                OnThisDayLibraryArea(
                    model: model, isShown: true, cover: OnThisDayLibraryCover(presentationShows: presentation),
                    thumbnails: fixture.feed, streamer: nil, placement: fixture.placement,
                    gridProxy: fixture.proxy, onOpen: { _, _ in }, onHidden: { _ in }
                )
                .environment(\.protectedContentIsCovered, protected)
            }
        }

        @MainActor
        private final class Fixture {
            let directory: URL
            let feed: ThumbnailFeedCore
            let placement = OnThisDayLibraryPlacement()
            let proxy = GridProxy<PhotoUID>()
            let window: NSWindow
            private var host: NSHostingView<Harness>?

            init() throws {
                _ = NSApplication.shared
                directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                feed = ThumbnailFeedCore(cache: ThumbnailCache(rootDirectory: directory), loader: NoThumbnails())
                window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.borderless],
                    backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
            }

            func makeModel() -> OnThisDayModel {
                OnThisDayModel(
                    accountID: UUID().uuidString, seenStore: NoRecord<OnThisDaySeenRecord>(),
                    hiddenStore: NoRecord<OnThisDayHiddenSet>(), observesSystemChanges: false)
            }

            /// Shows `harness`; SwiftUI applies it with its next updates.
            func show(_ harness: Harness) {
                if let host {
                    host.rootView = harness
                } else {
                    let host = NSHostingView(rootView: harness)
                    host.frame = window.contentLayoutRect
                    window.contentView = host
                    self.host = host
                }
            }

            /// Lets SwiftUI run its updates until `condition` holds, for at most 3 seconds.
            func settles(_ condition: () -> Bool) -> Bool {
                let deadline = Date().addingTimeInterval(3)
                while !condition(), Date() < deadline {
                    host?.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                }
                return condition()
            }

            func close() {
                window.contentView = nil
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }

    private struct NoThumbnails: ThumbnailBatchLoader {
        func loadThumbnails(
            for uids: [PhotoUID], onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
        ) async -> ThumbnailBatchLoadResult {
            ThumbnailBatchLoadResult()
        }
    }

    private final class NoRecord<Record: SealedRecord>: SealedRecordStoring {
        func record(forAccount accountID: String) -> StoreLookup<Record> { .absent }
        func save(_ record: Record, forAccount accountID: String) -> Bool { false }
    }
#endif
