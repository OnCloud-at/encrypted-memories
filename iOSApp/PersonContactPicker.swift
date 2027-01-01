import Contacts
import ContactsUI
import MLSearchCore
import MLSearchFeature
import SwiftUI

struct PersonContactPicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let select: (FaceContact) -> Void

    @MainActor static let present: PickPersonContact = { shown, select in
        AnyView(Self(isPresented: shown, select: select))
    }

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        context.coordinator.owner = self
        guard isPresented, host.viewIfLoaded?.window != nil, host.presentedViewController == nil else { return }
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        host.present(picker, animated: true)
    }

    final class Coordinator: NSObject, CNContactPickerDelegate {
        var owner: PersonContactPicker
        init(owner: PersonContactPicker) { self.owner = owner }

        func contactPickerDidCancel(_ picker: CNContactPickerViewController) { owner.isPresented = false }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            owner.select(FaceContact(contact))
            owner.isPresented = false
        }
    }
}

extension MobileLibraryModel {
    var peopleThumbnail: PeopleThumbnail {
        PeoplePortrait.reader(for: smartSearch) { [thumbnailFeed] in
            await thumbnailFeed?.feedCore.cachedDecoded(for: $0, mayDecode: $1)?.image
        }
    }
}
