import CoreLocation
import DesignSystemCore
import MapUIKitAdapter
import MediaLocationCore
import PhotoViewerCore
import PhotosCore
import SwiftUI
import UIKit

/// Presents the shared map host over the library's GPS index. Empty states distinguish scanning, no places,
/// and scan failures. Pins open the viewer; clusters open `MobileMapClusterSeriesScreen`.
struct MobileMapScreen: View {
    let openingViewResetSignal: Int
    @Binding var clusterPresentation: MobileMapClusterPresentation?
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(MobileSceneContext.self) private var sceneContext
    @Environment(MobileLibraryModel.self) private var model
    @Environment(MobileViewerRouter.self) private var viewerRouter
    @State private var networkMonitor = NetworkMonitor.shared
    /// Cached frosted-bar height. Reading the key window during `body` would trigger layout cycles.
    @State private var topFrostHeight: CGFloat = mobileTopBarFrostHeightDefault

    var body: some View {
        NavigationStack {
            // Reading `revision` registers this view with the @Observable index so it re-renders (and re-frames
            // the map) as the crawl adds coordinates.
            let revision = model.locationIndex.revision

            Group {
                if model.locationIndex.coordinates.isEmpty {
                    // Empty states distinguish scanning, no geotagged photos after completion, and probe
                    // failure. `.idle` keeps the generic message while the crawl has not started.
                    MapEmptyStateView(
                        MapEmptyState(isOnline: networkMonitor.isOnline, progress: model.locationIndex.scanProgress)
                    ) {
                        model.restartLocationCrawlIfNeeded()
                    }
                } else {
                    MobileLibraryMap(
                        index: model.locationIndex,
                        revision: revision,
                        openingViewResetSignal: openingViewResetSignal,
                        thumbnail: { model.thumbnailFeed?.memoryImage(for: $0) },
                        loadThumbnail: { await model.thumbnailFeed?.cachedImage(for: $0) },
                        onSelectPhoto: openPhoto,
                        onSelectCluster: { uids, coordinate in
                            let orderedUIDs = model.selectedUIDs(Set(uids))
                            let pager = PhotoLocationClusterPager(uids: Array(orderedUIDs.reversed()))
                            guard pager.totalCount > 0 else { return }
                            clusterPresentation = MobileMapClusterPresentation(pager: pager, coordinate: coordinate)
                        }
                    )
                    // Full-bleed under the navigation bar so the native iOS 26 Liquid Glass title floats over
                    // the map, mirroring the macOS map. The map pans freely underneath it.
                    .ignoresSafeArea()
                }
            }
            .overlay(alignment: .top) { TopFrostBar(height: topFrostHeight) }
            .task(id: verticalSizeClass) {
                await Task.yield()
                topFrostHeight = mobileTopBarFrostHeight(in: sceneContext)
            }
            .mobileNavigationTitle(PhotoFilter.map.title)
            .navigationDestination(item: $clusterPresentation) { presentation in
                MobileMapClusterSeriesScreen(pager: presentation.pager, coordinate: presentation.coordinate)
            }
            // Re-runs when the library finishes loading, so opening Map before the timeline is ready still starts
            // the crawl once items exist (the start is idempotent).
            .task(id: model.items.isEmpty) { model.startLocationCrawlIfNeeded() }
            .onChange(of: networkMonitor.didRecentlyRestoreConnection) { _, restored in
                if restored {
                    model.restartLocationCrawlIfNeeded()
                }
            }
        }
    }

    private func openPhoto(_ uid: PhotoUID) {
        guard let index = model.index(of: uid) else { return }  // O(1) via the snapshot index
        viewerRouter.presentation = MobileViewerPresentation(
            index: index, items: model.items, context: ViewerCollectionContext(filter: .map)
        )
    }
}

/// Identifiable payload for pushing the cluster series screen: the member UIDs and the cluster's center
/// coordinate (used for reverse-geocoding the title).
struct MobileMapClusterPresentation: Identifiable, Hashable {
    let id = UUID()
    let pager: PhotoLocationClusterPager
    let coordinate: CLLocationCoordinate2D

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: MobileMapClusterPresentation, rhs: MobileMapClusterPresentation) -> Bool {
        lhs.id == rhs.id
    }
}

/// SwiftUI wrapper around the shared UIKit map host. `revision` causes `updateUIView` to refresh the host
/// when the crawl adds coordinates.
private struct MobileLibraryMap: UIViewRepresentable {
    let index: PhotoLocationIndex
    let revision: Int
    let openingViewResetSignal: Int
    let thumbnail: (PhotoUID) -> UIImage?
    let loadThumbnail: (PhotoUID) async -> UIImage?
    let onSelectPhoto: (PhotoUID) -> Void
    let onSelectCluster: ([PhotoUID], CLLocationCoordinate2D) -> Void

    func makeUIView(context: Context) -> UIKitLibraryMapHostView {
        return UIKitLibraryMapHostView(
            index: index,
            visibleCoordinatePolicy: .standard,
            openingViewResetSignal: openingViewResetSignal,
            thumbnail: thumbnail,
            loadThumbnail: loadThumbnail,
            onSelectPhoto: onSelectPhoto,
            onSelectCluster: onSelectCluster
        )
    }

    func updateUIView(_ view: UIKitLibraryMapHostView, context: Context) {
        view.configure(
            thumbnail: thumbnail,
            loadThumbnail: loadThumbnail,
            onSelectPhoto: onSelectPhoto,
            onSelectCluster: onSelectCluster
        )
        view.refreshIfChanged(openingViewResetSignal: openingViewResetSignal)
    }
}
