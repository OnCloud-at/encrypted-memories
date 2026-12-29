import Foundation
import MapKit
import MediaLocationCore
import PhotosCore
import os

#if canImport(UIKit)
    import UIKit
#else
    import AppKit
#endif

/// Loads the map area that the library map opens at into MapKit's tile cache at launch, so the map draws at once
/// instead of showing its pins over an empty grey grid while the tiles arrive.
///
/// MapKit shares its tile cache between snapshots and map views and keeps it across launches. Measured on a Mac with
/// areas that were never shown: 1.1 to 3.0 s until an `MKMapView` drew them completely, 0.08 to 0.11 s after a
/// snapshot of the same area. The cost is one snapshot at the map's size; no map view stays loaded.
///
/// The tiles come from Apple and reveal the area where most photos were taken. The prewarm therefore runs only on a
/// device where the library map was shown before, and it uses the size that map had.
@MainActor
public final class PhotoMapPrewarmer {
    private static let logger = Logger(subsystem: "at.oncloud.encryptedmemories", category: "Map")
    private var framing: Task<Void, Never>?
    private var snapshotter: MKMapSnapshotter?
    private var prewarmedRect: MKMapRect?
    private let defaults: UserDefaults
    var isPrewarming: Bool { framing != nil || snapshotter != nil }

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func cancel() {
        framing?.cancel()
        framing = nil
        snapshotter?.cancel()
        snapshotter = nil
        prewarmedRect = nil
    }

    /// Called by the map loader whenever the map's size changes.
    nonisolated static func rememberViewport(_ size: CGSize, defaults: UserDefaults = .standard) {
        guard size.width > 0, size.height > 0, rememberedViewport(defaults: defaults) != size else { return }
        defaults.set("\(Double(size.width)),\(Double(size.height))", forKey: AppSettingsKey.libraryMapViewportSize)
    }

    nonisolated static func rememberedViewport(defaults: UserDefaults = .standard) -> CGSize? {
        guard let value = defaults.string(forKey: AppSettingsKey.libraryMapViewportSize) else { return nil }
        let parts = value.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { return nil }
        return CGSize(width: parts[0], height: parts[1])
    }

    public func prewarm(_ session: LocationCrawlSession) {
        framing?.cancel()
        framing = nil
        guard MapAndPlacesPolicy.isEnabled(defaults: defaults) else {
            cancel()
            return
        }
        guard let viewportSize = Self.rememberedViewport(defaults: defaults),
            !session.index.coordinates.isEmpty, ProcessInfo.processInfo.thermalState != .critical
        else { return }
        let owner = session.captureOwnerLease()
        let revision = session.index.revision
        let coordinates = session.index.coordinates
        framing = Task.detached(priority: .utility) { [weak self, weak session] in
            guard !Task.isCancelled else { return }
            let rect = PhotoMapAnnotationLoader.denseCoreMapRect(for: coordinates)
            await MainActor.run { [weak self, weak session] in
                guard let self, !Task.isCancelled else { return }
                self.framing = nil
                guard let session, session.captureOwnerLease() == owner, session.index.revision == revision,
                    MapAndPlacesPolicy.isEnabled(defaults: self.defaults),
                    Self.rememberedViewport(defaults: self.defaults) == viewportSize,
                    ProcessInfo.processInfo.thermalState != .critical, let rect,
                    let visible = Self.visibleMapRect(framing: rect, in: viewportSize)
                else { return }
                self.start(visible, in: viewportSize)
            }
        }
    }

    private func start(_ visible: MKMapRect, in viewportSize: CGSize) {
        guard !(prewarmedRect.map { MKMapRectEqualToRect($0, visible) } ?? false) else { return }
        // Another account's locations replaced the index: its area wins.
        snapshotter?.cancel()
        let options = MKMapSnapshotter.Options()
        options.mapRect = visible
        options.size = viewportSize
        options.pointOfInterestFilter = .excludingAll
        #if canImport(UIKit)
            options.traitCollection = UITraitCollection(userInterfaceStyle: Self.currentInterfaceStyle())
        #else
            options.appearance = NSApp.effectiveAppearance
        #endif
        let snapshotter = MKMapSnapshotter(options: options)
        self.snapshotter = snapshotter
        prewarmedRect = visible
        let start = Date()
        snapshotter.start { [weak self] _, error in
            let seconds = Date().timeIntervalSince(start)
            Self.logger.notice(
                "[Map] prewarm seconds=\(seconds, format: .fixed(precision: 2), privacy: .public) ok=\(error == nil, privacy: .public)"
            )
            Task { @MainActor in
                guard let self, self.snapshotter === snapshotter else { return }
                self.snapshotter = nil
                // A failed prewarm, for example offline, may run again at the next account load.
                if error != nil { self.prewarmedRect = nil }
            }
        }
    }

    /// The area an `MKMapView` of `size` shows after framing `rect` with the loader's padding: the rect scaled to fit
    /// inside the padded view, centred.
    nonisolated static func visibleMapRect(framing rect: MKMapRect, in size: CGSize) -> MKMapRect? {
        let padding = Double(PhotoMapAnnotationLoader.framingPadding) * 2
        let width = Double(size.width)
        let height = Double(size.height)
        guard width > padding, height > padding, rect.size.width > 0 || rect.size.height > 0 else { return nil }
        let pointsPerScreenPoint = max(rect.size.width / (width - padding), rect.size.height / (height - padding))
        let visibleWidth = width * pointsPerScreenPoint
        let visibleHeight = height * pointsPerScreenPoint
        return MKMapRect(
            x: rect.midX - visibleWidth / 2, y: rect.midY - visibleHeight / 2,
            width: visibleWidth, height: visibleHeight)
    }

    #if canImport(UIKit)
        private static func currentInterfaceStyle() -> UIUserInterfaceStyle {
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            return scene?.traitCollection.userInterfaceStyle ?? .unspecified
        }
    #endif
}
