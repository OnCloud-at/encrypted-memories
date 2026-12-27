import Foundation
import MapKit
import MediaLocationCore
import PhotosCore
import SQLiteTestSupport
import Testing

@testable import MapCore

#if DEBUG
    #if canImport(UIKit)
        import UIKit
        private typealias MapEdgeInsets = UIEdgeInsets
    #else
        private typealias MapEdgeInsets = NSEdgeInsets
    #endif

    @Suite @MainActor struct PhotoMapOpeningTests {
        @Test func retiredInitialWarmingDoesNotRestartForAHeldQuery() async throws {
            let index = PhotoLocationIndex()
            var time: TimeInterval = 0
            index.nowForTesting = { time }
            func points(_ range: Range<Int>) -> [PhotoCoordinate] {
                range.map {
                    PhotoCoordinate(
                        uid: PhotoUID(volumeID: "test", nodeID: "retired-crawl-\($0)"),
                        latitude: 20, longitude: 30, date: Date(timeIntervalSince1970: 1_700_000_000))
                }
            }
            index.updateScanProgress(PhotoLocationScanProgress(phase: .scanning))
            index.merge(points(0..<1000))
            let pause = AnalysisPause()
            index.beforePlaceAnalysisForTesting = { pause.wait() }
            defer { pause.release() }
            let query = index.querySnapshot()
            let reader = Task.detached {
                _ = await query.evidence.waitForWarming()
                return query.coordinates(
                    in: GeoBoundingBox(minLatitude: -90, maxLatitude: 90, minLongitude: -180, maxLongitude: 180))
            }
            try #require(await pause.entered.happens(), "The analysis must reach its pause")
            time = 10
            index.merge(points(1000..<1100))
            index.beforePlaceAnalysisForTesting = nil
            _ = index.placeEvidence()
            pause.release()
            let result = await reader.value
            #expect(query.evidence.analysisStartsForTesting == 1, "A retired admission must not restart in its reader")
            let returnedCount = result.count
            #expect(returnedCount == 0, "A retired unclassified query must not publish raw coordinates")
            await index.waitForPlaceEvidenceForTesting()
            #expect(index.placeEvidence().coordinates.count == 1100)
        }

        @Test(arguments: [false, true])
        func openingFramesBeforePublishingPins(initiallyEmpty: Bool) async throws {
            let index = PhotoLocationIndex()
            let map = OpeningMapView(frame: CGRect(x: 0, y: 0, width: 600, height: 600))
            map.setRegion(
                MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: 0, longitude: 0),
                    span: MKCoordinateSpan(latitudeDelta: 120, longitudeDelta: 240)), animated: false)
            let loader = PhotoMapAnnotationLoader(index: index, policy: .standard, onRemoved: { _ in })
            if initiallyEmpty {
                loader.attach(map, openingViewResetSignal: 1)
                await loader.waitForFramingForTesting()
                await loader.waitForReloadForTesting()
                #expect(map.annotations.isEmpty)
                loader.resetToOpeningView(on: 2)
                #expect(map.lastFrame == nil)
            }
            let point = PhotoCoordinate(
                uid: PhotoUID(volumeID: "test", nodeID: "point"), latitude: 20, longitude: 30, date: .now)
            index.replaceAll([point])
            let gate = FramingPause()
            loader.beforeFramingForTesting = { await gate.pause() }
            if initiallyEmpty {
                loader.refreshIfChanged(revision: index.revision)
            } else {
                loader.attach(map, openingViewResetSignal: 2)
            }
            defer { gate.release() }
            try #require(await gate.entered.happens(), "The framing must reach its pause")
            let ignoredSignal = initiallyEmpty ? 3 : 2
            if initiallyEmpty {
                loader.resetToOpeningView(on: ignoredSignal)
                #expect(map.lastFrame == nil)
            }
            loader.reloadVisible()
            await loader.waitForReloadForTesting()
            #expect(map.annotations.isEmpty, "The first pins must wait for the dense-core frame")
            gate.release()
            await loader.waitForFramingForTesting()
            await loader.waitForReloadForTesting()
            #expect(map.annotations.compactMap { $0 as? PhotoMapAnnotation }.count == 1)
            #expect(abs(map.region.center.latitude - point.latitude) < 0.1)
            #expect(abs(map.region.center.longitude - point.longitude) < 0.1)

            let openingFrame = try #require(map.lastFrame)
            map.setCenter(CLLocationCoordinate2D(latitude: 40, longitude: 50), animated: false)
            loader.resetToOpeningView(on: ignoredSignal)
            #expect(abs(map.region.center.latitude - 40) < 0.1)
            loader.resetToOpeningView(on: 4)
            let resetFrame = try #require(map.lastFrame)
            #expect(MKMapRectEqualToRect(resetFrame.rect, openingFrame.rect))
            #expect(resetFrame.padding == openingFrame.padding)
            #expect(resetFrame.animated)
            #expect(abs(map.region.center.latitude - point.latitude) < 0.1)
            #expect(abs(map.region.center.longitude - point.longitude) < 0.1)

            index.replaceAll([])
            map.setCenter(CLLocationCoordinate2D(latitude: 40, longitude: 50), animated: false)
            loader.resetToOpeningView(on: 5)
            #expect(abs(map.region.center.latitude - 40) < 0.1)
        }
    }

    @MainActor private final class OpeningMapView: MKMapView {
        private(set) var lastFrame: (rect: MKMapRect, padding: [CGFloat], animated: Bool)?

        override func setVisibleMapRect(_ rect: MKMapRect, edgePadding: MapEdgeInsets, animated: Bool) {
            lastFrame = (rect, [edgePadding.top, edgePadding.left, edgePadding.bottom, edgePadding.right], animated)
            super.setVisibleMapRect(rect, edgePadding: edgePadding, animated: false)
        }
    }

    /// Holds the framing worker until the test releases it, or until the worker is cancelled.
    private final class FramingPause: Sendable {
        let entered = AsyncTestSignal()
        private let released = AsyncTestSignal()
        func pause() async {
            entered.fire()
            await released.wait()
        }
        func release() { released.fire() }
    }

    /// Blocks the analysis worker until the test releases it. Every test releases it in a `defer`. The worker blocks a
    /// thread of the shared pool, so the hang limit also releases it: a full pool must not stop the limit of `happens()`.
    private final class AnalysisPause: @unchecked Sendable {
        let entered = AsyncTestSignal()
        private let condition = NSCondition()
        private var released = false
        func wait() {
            entered.fire()
            condition.lock()
            defer { condition.unlock() }
            let deadline = Date(timeIntervalSinceNow: TimeInterval(AsyncTestSignal.hangLimit.components.seconds))
            while !released && condition.wait(until: deadline) {}
        }
        func release() {
            condition.withLock {
                released = true
                condition.broadcast()
            }
        }
    }
#endif
