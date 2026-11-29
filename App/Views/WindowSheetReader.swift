import AppKit
import SwiftUI

/// Reports whether the window that hosts this view shows a sheet: an alert, a dialog or a sheet of the app. A sheet
/// covers the window's content, so the content can react, for example by stopping a video that plays in it.
struct WindowSheetReader: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
    }

    final class ReaderView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeObservers()
            guard let window else { return }
            let begin = NotificationCenter.default.addObserver(
                forName: NSWindow.willBeginSheetNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.onChange?(true) }
            }
            // A sheet can end while another one stays, for example an alert over a sheet.
            let end = NotificationCenter.default.addObserver(
                forName: NSWindow.didEndSheetNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.onChange?(self?.window?.attachedSheet != nil) }
            }
            observers = [begin, end]
            onChange?(window.attachedSheet != nil)
        }

        private func removeObservers() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
        }

        isolated deinit {
            removeObservers()
        }
    }
}
