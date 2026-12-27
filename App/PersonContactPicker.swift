import Contacts
import ContactsUI
import MLSearchCore
import MLSearchFeature
import PhotosCore
import SwiftUI

struct PersonContactPicker: View {
    let select: (String, FaceBirthDate?, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var allowed: Bool?
    private let store = CNContactStore()

    @MainActor static let present: PickPersonContact = { AnyView(Self(select: $0)) }

    var body: some View {
        Group {
            switch allowed {
            case .some(true):
                NativePicker(store: store, select: select, close: { dismiss() }, failed: { allowed = false })
                    .frame(width: 220, height: 32)
            case .some(false):
                VStack {
                    Text(L10n.string("people.contacts_unavailable"))
                    Button(L10n.string("action.done")) { dismiss() }
                }.padding()
            case nil:
                ProgressView().padding()
            }
        }
        .task {
            let granted = (try? await store.requestAccess(for: .contacts)) == true
            if !Task.isCancelled { allowed = granted }
        }
    }

    private struct NativePicker: NSViewRepresentable {
        let store: CNContactStore
        let select: (String, FaceBirthDate?, String) -> Void
        let close: () -> Void
        let failed: () -> Void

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
                guard
                    let details = try? owner.store.unifiedContact(
                        withIdentifier: contact.identifier, keysToFetch: PersonContactDetails.keys)
                else {
                    picker.delegate = nil
                    owner.failed()
                    return
                }
                PersonContactDetails.select(details, using: owner.select)
                owner.close()
            }

            func contactPickerDidClose(_ picker: CNContactPicker) { owner.close() }
        }
    }
}
