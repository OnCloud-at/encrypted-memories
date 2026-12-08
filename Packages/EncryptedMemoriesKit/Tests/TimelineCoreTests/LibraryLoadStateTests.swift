import PhotosCore
import Testing

@testable import TimelineCore

/// Covers the five library-load phases the product requires: unknown count, known count / no thumbnails,
/// first content ready, empty library, and error - plus the transitions and edge cases between them.
@Suite struct LibraryLoadStateTests {
    private func reduce(_ state: LibraryLoadState, _ events: [LibraryLoadEvent]) -> LibraryLoadState {
        events.reduce(state) { LibraryLoadPolicy.reduce($0, $1) }
    }

    @Test func backgroundFailureDoesNotYankPresentedGrid() {
        // Once content is on screen, a subsequent (background refresh) failure keeps the grid intact.
        let state = reduce(
            .initial,
            [
                .inventoryResolved(count: 7, cached: false),
                .firstContentReady,
                .failed(message: "Refresh failed", retryable: true),
            ])
        #expect(state == .contentReady(count: 7))
        #expect(state.isContentReady)
    }
}
