import AppKit
import SwiftUI

/// Reports what covers the window that hosts this view, so the content can react, for example by stopping a video that
/// plays in it:
/// - a sheet: an alert, a dialog or a sheet of the app attached to this window;
/// - a menu: a context menu, a pop-up or pull-down menu or a popover that opens while this window is the key window.
///   The menus of the menu bar do not cover the window's content and do not count.
struct WindowSheetReader: NSViewRepresentable {
    let onChange: (Bool) -> Void
    var onMenuChange: (Bool) -> Void = { _ in }

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        view.onMenuChange = onMenuChange
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
        view.onMenuChange = onMenuChange
    }

    final class ReaderView: NSView {
        var onChange: ((Bool) -> Void)?
        var onMenuChange: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []
        /// The menus and popovers of this window that are open now; a submenu opens inside its menu.
        private var openMenus = 0
        /// Whether this window is the key window; menus and popovers open in the key window.
        var isKeyWindow: (NSWindow?) -> Bool = { $0?.isKeyWindow == true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeObservers()
            guard let window else { return }
            let center = NotificationCenter.default
            let begin = center.addObserver(
                forName: NSWindow.willBeginSheetNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.onChange?(true) }
            }
            // A sheet can end while another one stays, for example an alert over a sheet.
            let end = center.addObserver(
                forName: NSWindow.didEndSheetNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.onChange?(self?.window?.attachedSheet != nil) }
            }
            // NSMenu: "Posted when menu tracking begins" and "Posted when menu tracking ends", with the menu as object.
            let menuBegin = center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main)
            {
                [weak self] note in
                let menu = note.object as? NSMenu
                MainActor.assumeIsolated { self?.menuBegan(menu) }
            }
            let menuEnd = center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) {
                [weak self] note in
                let menu = note.object as? NSMenu
                MainActor.assumeIsolated { self?.menuEnded(menu) }
            }
            let popoverShow = center.addObserver(forName: NSPopover.willShowNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.coverBegan() }
            }
            let popoverClose = center.addObserver(forName: NSPopover.didCloseNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.coverEnded() }
            }
            observers = [begin, end, menuBegin, menuEnd, popoverShow, popoverClose]
            onChange?(window.attachedSheet != nil)
        }

        /// A menu of the menu bar, or a submenu of one, belongs to no window's content.
        static func belongsToMenuBar(_ menu: NSMenu?, mainMenu: NSMenu?) -> Bool {
            var current = menu
            while let menu = current {
                if menu === mainMenu { return true }
                current = menu.supermenu
            }
            return false
        }

        private func menuBegan(_ menu: NSMenu?) {
            guard !Self.belongsToMenuBar(menu, mainMenu: NSApp.mainMenu) else { return }
            coverBegan()
        }

        private func menuEnded(_ menu: NSMenu?) {
            guard !Self.belongsToMenuBar(menu, mainMenu: NSApp.mainMenu) else { return }
            coverEnded()
        }

        /// Menus and popovers open in the key window; one that opens while another window is key does not cover this
        /// window.
        private func coverBegan() {
            guard isKeyWindow(window) else { return }
            openMenus += 1
            if openMenus == 1 { onMenuChange?(true) }
        }

        private func coverEnded() {
            guard openMenus > 0 else { return }
            openMenus -= 1
            if openMenus == 0 { onMenuChange?(false) }
        }

        private func removeObservers() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
            if openMenus > 0 {
                openMenus = 0
                onMenuChange?(false)
            }
        }

        isolated deinit {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
