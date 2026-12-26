import Foundation
import PhotosCore

public struct PeopleDirectory: Sendable {
    public let visible: [FacePerson]
    public let hidden: [FacePerson]
    public let named: [FacePerson]
    public let progress: Double?
    public enum Availability: Equatable, Sendable {
        case pending, awaitingDownload, unavailable
        case insufficientStorage(requiredBytes: Int64?)
    }
    public let availability: Availability

    init(_ people: [FacePerson], progress: Double?, availability: Availability = .pending) {
        self.availability = availability
        self.progress = progress
        hidden = people.filter { $0.isHidden && !$0.areDetailsUnreadable && $0.photoCount > 0 }
        named = people.filter { !$0.isHidden && $0.details.name != nil }
        visible =
            named.filter { $0.photoCount > 0 }
            + people.filter {
                !$0.isHidden && $0.photoCount >= SQLiteFaceStore.minimumPhotos && $0.details.name == nil
            }
    }
}

public enum PersonField: Sendable {
    case name(String?)
    case birthday(FaceBirthDate?)
    case contact(String?)
    case cover(FaceID?)

    func apply(to current: inout FacePersonDetails, expecting old: FacePersonDetails) throws {
        switch self {
        case .name(let name):
            guard current.name == old.name else { throw FaceStoreError.changed }
            current.name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            if current.name?.isEmpty == true { current.name = nil }
        case .birthday(let birthday):
            guard current.birthDate == old.birthDate else { throw FaceStoreError.changed }
            current.birthDate = birthday
        case .contact(let identifier):
            guard current.contactIdentifier == old.contactIdentifier else { throw FaceStoreError.changed }
            current.contactIdentifier = identifier
        case .cover(let cover):
            guard current.coverID == old.coverID else { throw FaceStoreError.changed }
            current.coverID = cover
        }
    }
}

public enum PersonEdit: Sendable {
    case update(FacePerson, [PersonField])
    case hide(FacePerson, Bool)
    case separate(FacePerson, Set<PhotoUID>)
    case merge([FacePerson], winner: FacePersonID, choices: FacePersonDetails?, progress: Progress? = nil)
    case undo(PersonCorrection)
}
