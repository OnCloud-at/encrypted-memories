import Contacts
import ContactsUI
import MLSearchCore
import SwiftUI

struct PersonContactPicker: UIViewControllerRepresentable {
    let select: (String, FaceBirthDate?, String) -> Void
    @Environment(\.dismiss) private var dismiss

    init(select: @escaping (String, FaceBirthDate?, String) -> Void) { self.select = select }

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
            var date: FaceBirthDate?
            if let value = contact.birthday, let year = value.year, year > 0,
                let month = value.month, let day = value.day
            {
                date = FaceBirthDate(year: year, month: month, day: day)
            }
            owner.select(CNContactFormatter.string(from: contact, style: .fullName) ?? "", date, contact.identifier)
            owner.dismiss()
        }
    }
}
