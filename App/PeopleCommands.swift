import AppKit
import MLSearchFeature
import PhotosCore
import SwiftUI

@MainActor final class PeopleMenuAction: NSObject {
    private let action: PersonPhotoAction

    init(_ action: PersonPhotoAction) { self.action = action }

    @objc func performPeopleAction() {
        guard MacAppProtection.shared.gate.admits(.app) else { return }
        Task { _ = await action.perform() }
    }
}

extension FocusedValues {
    @Entry var peoplePhotoActions: [PersonPhotoAction]?
}

struct PeoplePhotoCommands: Commands {
    @FocusedValue(\.peoplePhotoActions) private var actions

    var body: some Commands {
        if let actions, !actions.isEmpty {
            CommandMenu(L10n.string("people.image_menu")) {
                ForEach(actions, id: \.systemImage) { action in
                    Button(action.title) {
                        guard MacAppProtection.shared.gate.admits(.app) else { return }
                        Task { _ = await action.perform() }
                    }
                }
            }
        }
    }
}
