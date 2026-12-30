import Contacts
import ContactsUI
import MLSearchCore
import MLSearchFeature
import PhotosCore
import SwiftUI

struct PersonContactPicker: View {
    @Binding var isPresented: Bool
    let select: (FaceContact) -> Void
    @State private var allowed = false
    @State private var denied = false
    private let store = CNContactStore()

    @MainActor static let present: PickPersonContact = { shown, select in
        AnyView(Self(isPresented: shown, select: select))
    }

    var body: some View {
        Color.clear.background {
            if allowed {
                NativePicker(store: store, select: select, close: { isPresented = false })
            }
        }
        .task(id: isPresented) {
            guard isPresented else {
                allowed = false
                return
            }
            switch CNContactStore.authorizationStatus(for: .contacts) {
            case .authorized:
                allowed = true
            case .notDetermined:
                let granted = (try? await store.requestAccess(for: .contacts)) == true
                guard !Task.isCancelled else { return }
                allowed = granted
                if !granted { isPresented = false }
            default:
                isPresented = false
                denied = true
            }
        }
        .alert(L10n.string("people.contacts_denied"), isPresented: $denied) {
            Button(L10n.string("action.open_settings")) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts") {
                    NSWorkspace.shared.open(url)
                }
            }
            Button(L10n.string("action.cancel"), role: .cancel) {}
        }
    }

    private struct NativePicker: NSViewRepresentable {
        let store: CNContactStore
        let select: (FaceContact) -> Void
        let close: () -> Void

        func makeCoordinator() -> Coordinator { Coordinator(owner: self) }
        func makeNSView(context: Context) -> Anchor {
            let view = Anchor()
            view.present = context.coordinator.show
            return view
        }
        func updateNSView(_ view: Anchor, context: Context) {}
        static func dismantleNSView(_ view: Anchor, coordinator: Coordinator) {
            coordinator.picker.delegate = nil
            coordinator.picker.close()
        }

        final class Anchor: NSView {
            var present: ((NSView) -> Void)?
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                guard window != nil, let present else { return }
                self.present = nil
                present(self)
            }
        }

        @MainActor final class Coordinator: NSObject, @preconcurrency CNContactPickerDelegate {
            let picker = CNContactPicker()
            let owner: NativePicker

            init(owner: NativePicker) { self.owner = owner }

            func show(from view: NSView) {
                picker.delegate = self
                picker.showRelative(to: view.bounds, of: view, preferredEdge: .maxY)
            }

            func contactPicker(_ picker: CNContactPicker, didSelect contact: CNContact) {
                let details = try? owner.store.unifiedContact(
                    withIdentifier: contact.identifier, keysToFetch: FaceContact.contactKeys)
                owner.select(FaceContact(details ?? contact))
                owner.close()
            }

            func contactPickerDidClose(_ picker: CNContactPicker) { owner.close() }
        }
    }
}
