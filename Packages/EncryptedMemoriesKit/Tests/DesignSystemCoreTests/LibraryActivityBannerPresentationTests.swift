import Testing

@testable import DesignSystemCore

/// One rule decides the library activity pill on macOS, iOS and iPadOS. Each test fails when its input is ignored.
@Suite struct LibraryActivityBannerPresentationTests {
    @Test func nothingToReportHidesThePill() {
        #expect(!isPresented())
    }

    @Test func connectivityShowsOnEverySurface() {
        for connectivity in [LibraryConnectivityBannerState.offline, .connectionRestored] {
            #expect(isPresented(connectivity: connectivity, showsLibrary: false))
        }
    }

    /// The Mac shows the result of an upload, backup or manual refresh also outside the library grid.
    @Test func aRefreshMessageShowsOnEverySurface() {
        #expect(isPresented(hasRefreshMessage: true, showsLibrary: false))
    }

    /// A saved library on screen that is not yet current, on macOS, iOS and iPadOS.
    @Test func aLaunchRefreshShowsOverTheLibrary() {
        #expect(isPresented(isRefreshingAtLaunch: true))
    }

    @Test func thumbnailWorkShowsOverTheLibrary() {
        #expect(isPresented(hasThumbnailWork: true))
    }

    /// The Mac viewer, a route without a timeline, and the iPhone and iPad search surface hide the library notice.
    @Test func theLibraryNoticeStaysOverTheLibrary() {
        #expect(!isPresented(isRefreshingAtLaunch: true, hasThumbnailWork: true, showsLibrary: false))
    }

    private func isPresented(
        connectivity: LibraryConnectivityBannerState = .hidden,
        hasRefreshMessage: Bool = false,
        isRefreshingAtLaunch: Bool = false,
        hasThumbnailWork: Bool = false,
        showsLibrary: Bool = true
    ) -> Bool {
        LibraryActivityBannerPresentation.isPresented(
            connectivity: connectivity, hasRefreshMessage: hasRefreshMessage,
            isRefreshingAtLaunch: isRefreshingAtLaunch, hasThumbnailWork: hasThumbnailWork,
            showsLibrary: showsLibrary)
    }
}
