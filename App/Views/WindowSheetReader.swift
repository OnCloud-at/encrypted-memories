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
    var onPopoverOpen: () -> Void = {}

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        view.onMenuChange = onMenuChange
        view.onPopoverOpen = onPopoverOpen
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
        view.onMenuChange = onMenuChange
        view.onPopoverOpen = onPopoverOpen
    }

    final class ReaderView: NSView {
        var onChange: ((Bool) -> Void)?
        var onMenuChange: ((Bool) -> Void)?
        var onPopoverOpen: (() -> Void)?
        private var observers: [NSObjectProtocol] = []
        /// The menus and popovers that opened in this window and are open now; a submenu opens inside its menu. The end
        /// of a menu or popover that did not open here, for example in another window, changes nothing.
        private var openMenus: Set<ObjectIdentifier> = []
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
                [weak self] note in
                let popover = note.object.map { ObjectIdentifier($0 as AnyObject) }
                MainActor.assumeIsolated {
                    guard let self, self.isKeyWindow(self.window) else { return }
                    self.onPopoverOpen?()
                    self.coverBegan(popover)
                }
            }
            let popoverClose = center.addObserver(forName: NSPopover.didCloseNotification, object: nil, queue: .main) {
                [weak self] note in
                let popover = note.object.map { ObjectIdentifier($0 as AnyObject) }
                MainActor.assumeIsolated { self?.coverEnded(popover) }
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
            coverBegan(menu.map(ObjectIdentifier.init))
        }

        private func menuEnded(_ menu: NSMenu?) {
            guard !Self.belongsToMenuBar(menu, mainMenu: NSApp.mainMenu) else { return }
            coverEnded(menu.map(ObjectIdentifier.init))
        }

        /// Menus and popovers open in the key window; one that opens while another window is key does not cover this
        /// window.
        private func coverBegan(_ cover: ObjectIdentifier?) {
            guard isKeyWindow(window), let cover else { return }
            let wasOpen = !openMenus.isEmpty
            openMenus.insert(cover)
            if !wasOpen { onMenuChange?(true) }
        }

        private func coverEnded(_ cover: ObjectIdentifier?) {
            guard let cover, openMenus.remove(cover) != nil else { return }
            if openMenus.isEmpty { onMenuChange?(false) }
        }

        private func removeObservers() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
            if !openMenus.isEmpty {
                openMenus = []
                onMenuChange?(false)
            }
        }

        isolated deinit {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
