import Contacts
import Foundation
import MLSearchCore

enum PersonContactDetails {
    static var keys: [any CNKeyDescriptor] {
        [CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactBirthdayKey as NSString]
    }

    static func select(_ contact: CNContact, using selection: (String, FaceBirthDate?, String) -> Void) {
        let nameKeys = CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
        let name =
            contact.areKeysAvailable([nameKeys]) ? CNContactFormatter.string(from: contact, style: .fullName) : nil
        let birthday = contact.isKeyAvailable(CNContactBirthdayKey) ? contact.birthday : nil
        let date = birthday.flatMap { value -> FaceBirthDate? in
            guard let year = value.year, year > 0, let month = value.month, let day = value.day,
                DateComponents(year: year, month: month, day: day).isValidDate(in: Calendar(identifier: .gregorian))
            else { return nil }
            return FaceBirthDate(year: year, month: month, day: day)
        }
        selection(name ?? "", date, contact.identifier)
    }
}
