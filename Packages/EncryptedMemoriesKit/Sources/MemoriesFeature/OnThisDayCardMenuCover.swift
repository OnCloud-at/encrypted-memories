import Foundation
import Observation

/// Tracks the card's menu independently of window presentations, which can miss compact menus on iPad.
@MainActor @Observable
final class OnThisDayCardMenuCover {
    struct Menu: Equatable {
        let card: UUID
        let configuration: NSUUID
    }

    private var activeMenu: Menu?
    var isCovered: Bool { activeMenu != nil }

    func menuDidOpen(_ menu: Menu) {
        activeMenu = menu
    }

    func menuWillEnd(_ menu: Menu, afterDismissal: ((@escaping () -> Void) -> Void)? = nil) {
        let close: () -> Void = { [weak self] in self?.clearMenu { $0 == menu } }
        if let afterDismissal {
            afterDismissal(close)
        } else {
            close()
        }
    }

    func cardDidDetach(_ card: UUID) {
        clearMenu { $0.card == card }
    }

    func areaDidDisappear() {
        activeMenu = nil
    }

    private func clearMenu(matching matches: (Menu) -> Bool) {
        guard let activeMenu, matches(activeMenu) else { return }
        self.activeMenu = nil
    }
}
