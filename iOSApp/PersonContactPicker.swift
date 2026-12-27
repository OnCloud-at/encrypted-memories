import Contacts
import ContactsUI
import MLSearchCore
import MLSearchFeature
import SwiftUI

struct PersonContactPicker: UIViewControllerRepresentable {
    let select: (FaceContact) -> Void
    @Environment(\.dismiss) private var dismiss

    init(select: @escaping (FaceContact) -> Void) { self.select = select }

    @MainActor static let present: PickPersonContact = { shown, select in
        AnyView(Color.clear.sheet(isPresented: shown) { Self(select: select) })
    }

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }
    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: CNContactPickerViewController, context: Context) {}

    final class Coordinator: NSObject, CNContactPickerDelegate {
        private let owner: PersonContactPicker
        init(owner: PersonContactPicker) { self.owner = owner }

        func contactPickerDidCancel(_ picker: CNContactPickerViewController) { owner.dismiss() }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            owner.select(FaceContact(contact))
            owner.dismiss()
        }
    }
}

extension MobileLibraryModel {
    var peopleThumbnail: PeopleThumbnail {
        { await self.thumbnailFeed?.feedCore.cachedDecoded(for: $0)?.image }
    }
}
