import AppKit
import PhotosCore
import XCTest

#if DEBUG
    @MainActor
    final class MacMemorySharePresenterTests: XCTestCase {
        func testDismissingTheSharePickerDeletesItsOwnedOriginal() throws {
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

            presenter.sharingServicePicker(picker, didChoose: nil)

            XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        }
    }
#endif
