import AppKit
import PhotosCore
import XCTest

#if DEBUG
    @MainActor
    final class MacMemorySharePresenterTests: XCTestCase {
        func testDismissingTheSharePickerDeletesItsOwnedOriginal() throws {
            try withPreparedPicker { presenter, picker, original in
                presenter.sharingServicePicker(picker, didChoose: nil)
                XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
            }
        }

        func testChoosingAServiceKeepsTheOriginalAvailable() throws {
            try withPreparedPicker { presenter, picker, original in
                let service = NSSharingService(
                    title: "Test", image: NSImage(size: .init(width: 1, height: 1)), alternateImage: nil,
                    handler: {})
                presenter.sharingServicePicker(picker, didChoose: service)
                XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
            }
        }

        private func withPreparedPicker(
            _ body: (MacMemorySharePresenter, NSSharingServicePicker, URL) -> Void
        ) throws {
            let exporter = TemporaryOriginalExporter()
            let directory = exporter.makeExportDirectory()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let original = directory.appendingPathComponent("fixture.jpg")
            defer { exporter.cleanup([original]) }
            try Data([1, 2, 3]).write(to: original)
            let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let anchor = NSView()
            window.contentView = anchor
            let presenter = MacMemorySharePresenter()
            let picker = presenter.preparePickerForTesting(urls: [original], anchor: anchor, window: window)
            XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))

            body(presenter, picker, original)
        }
    }
#endif
