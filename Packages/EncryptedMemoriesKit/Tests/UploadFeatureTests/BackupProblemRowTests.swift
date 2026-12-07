#if os(macOS)
    import AppKit
    import CoreGraphics
    import Observation
    import PhotosCore
    import SwiftUI
    import UploadCore
    import XCTest

    @testable import UploadFeature

    /// Problem-list rows without a Photos source reserve the same thumbnail square as rows with one, show the same
    /// gray placeholder, and ask for no picture. The rendering assertions run on macOS only: their harness draws
    /// through an AppKit window, while the row view itself is shared with iOS and iPadOS.
    @MainActor
    final class BackupProblemRowTests: XCTestCase {
        private static let renderedWidth = 320
        private static let renderedHeight = 80
        private static let photo = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "fixture-x")

        func testReplacingTheModelLoadsThePictureForTheSameUID() async throws {
            let first = BackupProblemPreviewModel { _ in nil }
            first.open()
            defer { first.close() }
            let loads = LoadLog()
            loads.image = Self.magentaBitmap()
            let second = BackupProblemPreviewModel(load: loads.load)
            second.open()
            defer { second.close() }
            let box = PreviewModelBox(previews: first)
            let renderer = LiveRowRenderer(view: BoxedProblemRow(item: Self.item(source: Self.photo), box: box))
            defer { renderer.close() }
            try await renderer.settle()
            XCTAssertNil(try renderer.snapshot().magentaColumns())

            box.previews = second
            try await renderer.settle()
            XCTAssertEqual(loads.requested, [try XCTUnwrap(BackupProblemPreviewModel.uid(for: Self.photo)).nodeID])
            XCTAssertNotNil(
                try renderer.snapshot().magentaColumns(), "the new model's picture replaces the placeholder")
        }

        func testReplacingTheModelKeepsThePictureWhileTheNewLoadIsPending() async throws {
            let first = BackupProblemPreviewModel { _ in Self.magentaBitmap() }
            first.open()
            defer { first.close() }
            let held = HeldLoad()
            let second = BackupProblemPreviewModel(load: held.load)
            second.open()
            defer {
                held.finish()
                second.close()
            }
            let box = PreviewModelBox(previews: first)
            let renderer = LiveRowRenderer(view: BoxedProblemRow(item: Self.item(source: Self.photo), box: box))
            defer { renderer.close() }
            try await renderer.settle()
            XCTAssertNotNil(try renderer.snapshot().magentaColumns())
            box.previews = second
            try await renderer.settle()
            XCTAssertTrue(held.started, "the replacement model starts its load")
            XCTAssertNotNil(try renderer.snapshot().magentaColumns(), "the picture stays visible during the load")
            held.finish()
            try await renderer.settle()
            let replacement = try renderer.snapshot()
            XCTAssertNil(replacement.magentaColumns(), "the old picture is replaced")
            XCTAssertNotNil(replacement.cyanColumns(), "the new picture is visible")
        }

        // MARK: - Building

        private static func item(source: UploadSourceIdentity?) -> BackupFailedItem {
            BackupFailedItem(
                id: "fixture", filename: "Fixture.heic", reason: "Fixture reason", isPermanent: false,
                source: source)
        }

        /// The one preview square the row loads, in a color no other row content uses.
        nonisolated fileprivate static func magentaBitmap() -> CGImage? {
            bitmap(red: 1, green: 0, blue: 1)
        }

        nonisolated fileprivate static func cyanBitmap() -> CGImage? {
            bitmap(red: 0, green: 1, blue: 1)
        }

        nonisolated private static func bitmap(red: CGFloat, green: CGFloat, blue: CGFloat) -> CGImage? {
            let side = 8
            guard
                let context = CGContext(
                    data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            return context.makeImage()
        }
    }

    /// Records every picture request of a preview model.
    @MainActor
    private final class LoadLog {
        private(set) var requested: [String] = []
        var image: CGImage?

        func load(_ uid: PhotoUID) async -> CGImage? {
            requested.append(uid.nodeID)
            return image
        }
    }

    @MainActor
    private final class HeldLoad {
        private(set) var started = false
        private var continuation: CheckedContinuation<CGImage?, Never>?

        func load(_ uid: PhotoUID) async -> CGImage? {
            started = true
            return await withCheckedContinuation { continuation = $0 }
        }

        func finish() {
            continuation?.resume(returning: BackupProblemRowTests.cyanBitmap())
            continuation = nil
        }
    }

    /// Holds the preview model of a mounted row so a test can add or remove it while the row keeps its uid.
    @MainActor
    @Observable
    private final class PreviewModelBox {
        var previews: BackupProblemPreviewModel?
        init(previews: BackupProblemPreviewModel? = nil) { self.previews = previews }
    }

    /// A problem row whose previews model comes from a mutable box, not from the row's initializer.
    private struct BoxedProblemRow: View {
        let item: BackupFailedItem
        let box: PreviewModelBox

        var body: some View {
            BackupProblemRow(item: item, previews: box.previews)
        }
    }

    /// A row view in a live window whose picture task can run. `close` removes the window.
    @MainActor
    private final class LiveRowRenderer {
        private static let width = 320
        private static let height = 80
        private let host: NSHostingView<AnyView>
        private let window: NSWindow

        init(view: some View) {
            let framed = AnyView(
                view.frame(width: CGFloat(Self.width), height: CGFloat(Self.height))
                    .background(Color.white).environment(\.colorScheme, .light))
            host = NSHostingView(rootView: framed)
            host.frame = NSRect(x: 0, y: 0, width: Self.width, height: Self.height)
            window = NSWindow(
                contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            window.orderFrontRegardless()
        }

        func close() {
            window.orderOut(nil)
        }

        /// Lets the mounted row redraw while its picture task settles.
        func settle() async throws {
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
        }

        func snapshot() throws -> DrawnPixels {
            let rep = try XCTUnwrap(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Self.width, pixelsHigh: Self.height,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: Self.width * 4, bitsPerPixel: 32))
            host.cacheDisplay(in: host.bounds, to: rep)
            return DrawnPixels(rep: rep)
        }
    }

    /// The cached pixels of one rendered row: ink for the layout, magenta for the loaded preview square.
    private struct DrawnPixels {
        let width: Int
        let height: Int
        private let colors: [[NSColor]]

        init(rep: NSBitmapImageRep) {
            let width = rep.pixelsWide
            let height = rep.pixelsHigh
            self.width = width
            self.height = height
            colors = (0..<height).map { y in
                (0..<width).map { x in rep.colorAt(x: x, y: y) ?? NSColor.white }
            }
        }

        /// The columns of the loaded preview square.
        func magentaColumns() -> Range<Int>? {
            columns { $0.redComponent > 0.78 && $0.greenComponent < 0.24 && $0.blueComponent > 0.78 }
        }

        func cyanColumns() -> Range<Int>? {
            columns { $0.redComponent < 0.24 && $0.greenComponent > 0.78 && $0.blueComponent > 0.78 }
        }

        private func columns(matching predicate: (NSColor) -> Bool) -> Range<Int>? {
            let present = (0..<height).flatMap { y in (0..<width).filter { x in predicate(colors[y][x]) } }
            guard let first = present.min(), let last = present.max() else { return nil }
            return first..<(last + 1)
        }
    }

#endif
