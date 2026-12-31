#if os(macOS)
    import AppKit
    import PhotosCore
    import SwiftUI

    @MainActor
    final class OnThisDayMacCardMenuAnchor {
        var showShare: () -> Void = {}
    }

    /// Builds the native menu with the actions for the card visible when it opens.
    struct OnThisDayMacCardMenu<Media: View>: NSViewRepresentable {
        let media: Media
        let anchor: OnThisDayMacCardMenuAnchor
        let cover: OnThisDayCardMenuCover
        let onReveal: () -> Void
        let onShare: ((NSView) -> (@MainActor () -> Void)?)?
        let onHide: () -> Void

        func makeNSView(context: Context) -> Host { Host(rootView: media) }

        func updateNSView(_ host: Host, context: Context) {
            host.rootView = media
            host.makeMenu = { [weak host] in
                guard let host else { return nil }
                return Menu(
                    cover: cover, cardID: host.cardID, onReveal: onReveal, onShare: onShare?(host), onHide: onHide)
            }
            anchor.showShare = { [weak host] in
                if let host { onShare?(host)?() }
            }
        }

        static func dismantleNSView(_ host: Host, coordinator: ()) {
            host.makeMenu = nil
        }

        final class Host: NSHostingView<Media> {
            let cardID = UUID()
            var makeMenu: (() -> NSMenu?)?

            override func menu(for event: NSEvent) -> NSMenu? {
                let location = convert(event.locationInWindow, from: nil)
                guard OnThisDayMotion.cardShape.path(in: bounds).contains(location) else { return nil }
                return makeMenu?()
            }

            override func accessibilityPerformShowMenu() -> Bool {
                guard window != nil, let menu = makeMenu?() else { return false }
                let origin = NSPoint(x: bounds.minX, y: isFlipped ? bounds.maxY : bounds.minY)
                return menu.popUp(positioning: nil, at: origin, in: self)
            }
        }

        private final class Menu: NSMenu, NSMenuDelegate {
            private let cover: OnThisDayCardMenuCover
            private let identity: OnThisDayCardMenuCover.Menu
            private let onReveal: () -> Void
            private let onShare: (@MainActor () -> Void)?
            private let onHide: () -> Void

            init(
                cover: OnThisDayCardMenuCover, cardID: UUID, onReveal: @escaping () -> Void,
                onShare: (@MainActor () -> Void)?, onHide: @escaping () -> Void
            ) {
                self.cover = cover
                identity = .init(card: cardID, configuration: NSUUID())
                self.onReveal = onReveal
                self.onShare = onShare
                self.onHide = onHide
                super.init(title: "")
                delegate = self
                append(OnThisDayText.showInLibrary, symbol: "photo.on.rectangle", action: #selector(reveal))
                if onShare != nil {
                    let action = PhotoContextMenuAction.share
                    append(action.title, symbol: action.systemImage, action: #selector(share))
                }
                append(OnThisDayText.hideMemory, symbol: "eye.slash", action: #selector(hide))
            }

            @available(*, unavailable)
            required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

            private func append(_ title: String, symbol: String, action: Selector) {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                item.target = self
                addItem(item)
            }

            func menuWillOpen(_ menu: NSMenu) { cover.menuDidOpen(identity) }
            func menuDidClose(_ menu: NSMenu) { cover.menuWillEnd(identity) }

            @objc private func reveal() { onReveal() }
            @MainActor @objc private func share() { onShare?() }
            @objc private func hide() { onHide() }
        }
    }
#endif
