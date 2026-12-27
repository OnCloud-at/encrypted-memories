import AppKit
import MapCore
import MapKit
import MediaLocationCore
import PhotosCore
import SwiftUI

/// The library map: a native MapKit map (Apple tiles, no API key) with clustered photo badges over the
/// shared, encrypted `PhotoLocationIndex`.
///
/// Only the final Core display cells in the visible map rect (+ margin) are placed, so even a large library
/// remains bounded while every represented UID stays in exactly one visible count. Annotations refresh as
/// the background GPS crawl fills the index (the `revision` binding).
public struct LibraryMapView: NSViewRepresentable {
    let index: PhotoLocationIndex
    private let openingViewResetSignal: Int
    private let thumbnail: (PhotoUID) -> NSImage?
    private let loadThumbnail: (PhotoUID) async -> NSImage?
    private let onSelectPhoto: (PhotoUID) -> Void
    private let onSelectCluster: ([PhotoUID], CLLocationCoordinate2D) -> Void

    public init(
        index: PhotoLocationIndex,
        openingViewResetSignal: Int = 0,
        thumbnail: @escaping (PhotoUID) -> NSImage?,
        loadThumbnail: @escaping (PhotoUID) async -> NSImage?,
        onSelectPhoto: @escaping (PhotoUID) -> Void,
        onSelectCluster: @escaping ([PhotoUID], CLLocationCoordinate2D) -> Void = { _, _ in }
    ) {
        self.index = index
        self.openingViewResetSignal = openingViewResetSignal
        self.thumbnail = thumbnail
        self.loadThumbnail = loadThumbnail
        self.onSelectPhoto = onSelectPhoto
        self.onSelectCluster = onSelectCluster
    }

    public func makeNSView(context: Context) -> MKMapView {
        let map = ResizeAwareMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = false
        map.isPitchEnabled = false
        map.pointOfInterestFilter = .excludingAll
        map.register(PhotoAnnotationView.self, forAnnotationViewWithReuseIdentifier: PhotoAnnotationView.reuseID)
        context.coordinator.attach(map, openingViewResetSignal: openingViewResetSignal)
        return map
    }

    public func updateNSView(_ map: MKMapView, context: Context) {
        context.coordinator.thumbnail = thumbnail
        context.coordinator.loadThumbnail = loadThumbnail
        context.coordinator.onSelectPhoto = onSelectPhoto
        context.coordinator.onSelectCluster = onSelectCluster
        context.coordinator.refreshIfChanged(revision: index.revision, openingViewResetSignal: openingViewResetSignal)
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(
            index: index, thumbnail: thumbnail, loadThumbnail: loadThumbnail,
            onSelectPhoto: onSelectPhoto, onSelectCluster: onSelectCluster)
    }

    @MainActor
    public final class Coordinator: NSObject, MKMapViewDelegate {
        var thumbnail: (PhotoUID) -> NSImage?
        var loadThumbnail: (PhotoUID) async -> NSImage?
        var onSelectPhoto: (PhotoUID) -> Void
        var onSelectCluster: ([PhotoUID], CLLocationCoordinate2D) -> Void
        private weak var map: MKMapView?
        private let thumbnailLoads = MapThumbnailLoads<NSImage>()
        /// Shared engine (MapCore): framing, off-main aggregation, diff, generation guard, add/remove.
        private var loader: PhotoMapAnnotationLoader!

        init(
            index: PhotoLocationIndex,
            thumbnail: @escaping (PhotoUID) -> NSImage?,
            loadThumbnail: @escaping (PhotoUID) async -> NSImage?,
            onSelectPhoto: @escaping (PhotoUID) -> Void,
            onSelectCluster: @escaping ([PhotoUID], CLLocationCoordinate2D) -> Void
        ) {
            self.thumbnail = thumbnail
            self.loadThumbnail = loadThumbnail
            self.onSelectPhoto = onSelectPhoto
            self.onSelectCluster = onSelectCluster
            super.init()
            self.loader = PhotoMapAnnotationLoader(
                index: index,
                policy: .standard,
                onRemoved: { [weak self] uids in
                    guard let self else { return }
                    self.thumbnailLoads.cancel(uids)
                }
            )
        }

        func attach(_ map: MKMapView, openingViewResetSignal: Int) {
            self.map = map
            (map as? ResizeAwareMapView)?.onBoundsSizeChange = { [weak self] in
                self?.loader.reloadVisible()
            }
            loader.attach(map, openingViewResetSignal: openingViewResetSignal)
        }

        func refreshIfChanged(revision: Int, openingViewResetSignal: Int) {
            loader.refreshIfChanged(revision: revision)
            loader.resetToOpeningView(on: openingViewResetSignal)
        }

        // MARK: MKMapViewDelegate

        public func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            guard !mapView.inLiveResize else { return }
            loader.reloadVisible()
        }

        public func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let photo = annotation as? PhotoMapAnnotation else { return nil }
            let view =
                mapView.dequeueReusableAnnotationView(withIdentifier: PhotoAnnotationView.reuseID, for: annotation)
                as! PhotoAnnotationView
            let image = thumbnail(photo.uid)
            view.setThumbnail(image)
            // A single cell can aggregate many photos (the minCellMeters floor merges a same-place
            // burst); show its true count so a multi-photo pin doesn't masquerade as a single picture.
            view.setCount(photo.memberCount)
            if image == nil {
                thumbnailLoads.requestIfNeeded(photo.uid, load: loadThumbnail) { [weak self] image, uid in
                    self?.applyLoadedThumbnail(image, for: uid)
                }
            }
            return view
        }

        public func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            if let photo = view.annotation as? PhotoMapAnnotation {
                switch photo.selection {
                case .photo(let uid): onSelectPhoto(uid)
                case .cluster(let uids, let coordinate): onSelectCluster(uids, coordinate)
                }
                mapView.deselectAnnotation(view.annotation, animated: false)
            }
        }

        private func applyLoadedThumbnail(_ image: NSImage, for uid: PhotoUID) {
            guard let map else { return }

            if let annotation = loader.annotation(for: uid),
                let view = map.view(for: annotation) as? PhotoAnnotationView
            {
                view.setThumbnail(image)
            }
        }
    }
}

/// MKMapView does not promise a region callback for every split-view/window resize. This narrow AppKit host
/// reports point-size changes to the shared loader so its horizontal/vertical cell budgets remain accurate.
@MainActor
private final class ResizeAwareMapView: MKMapView {
    var onBoundsSizeChange: (() -> Void)?
    private var lastBoundsSize = CGSize.zero

    override func layout() {
        super.layout()
        let size = bounds.size
        guard size != lastBoundsSize else { return }
        lastBoundsSize = size
        guard !inLiveResize else { return }
        onBoundsSizeChange?()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        lastBoundsSize = bounds.size
        onBoundsSizeChange?()
    }
}
