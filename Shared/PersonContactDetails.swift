import Contacts
import Foundation
import MLSearchCore

extension FaceContact {
    static var contactKeys: [any CNKeyDescriptor] {
        [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactNicknameKey as NSString, CNContactBirthdayKey as NSString,
        ]
    }

    init(_ contact: CNContact) {
        let nameKeys = CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
        let name =
            contact.areKeysAvailable([nameKeys]) ? CNContactFormatter.string(from: contact, style: .fullName) : nil
        let nickname = contact.isKeyAvailable(CNContactNicknameKey) ? contact.nickname : ""
        let birthday = contact.isKeyAvailable(CNContactBirthdayKey) ? contact.birthday : nil
        let date = birthday.flatMap { value -> FaceBirthDate? in
            guard value.year.map({ $0 > 0 }) ?? true, let month = value.month, let day = value.day,
                DateComponents(year: value.year ?? 2000, month: month, day: day)
                    .isValidDate(in: Calendar(identifier: .gregorian))
            else { return nil }
            return FaceBirthDate(year: value.year, month: month, day: day)
        }
        self.init(name: name ?? "", nickname: nickname.isEmpty ? nil : nickname, birthday: date)
    }
}
