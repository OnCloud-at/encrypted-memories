import Foundation
import PhotosCore

struct PeopleVisibility: Sendable {
    let revision: MLNameRevision
    let people: [FacePersonID: MLNameRevision]

    func includes(_ person: FacePersonID) -> Bool { people[person]?.valid != false }

    func filter<Member>(_ members: [Member], identifiedBy id: (Member) -> FacePersonID) -> [Member] {
        revision.valid ? members : members.filter { includes(id($0)) }
    }
}

public struct PeopleDirectory: Sendable {
    private let visiblePeople: [FacePerson]
    private let hiddenPeople: [FacePerson]
    private let namedPeople: [FacePerson]
    private let mergeCandidates: Set<FacePersonID>
    var visibility: PeopleVisibility?
    package let isAuthoritative: Bool
    public var visible: [FacePerson] { visibility?.filter(visiblePeople, identifiedBy: \.id) ?? visiblePeople }
    public var hidden: [FacePerson] { visibility?.filter(hiddenPeople, identifiedBy: \.id) ?? hiddenPeople }
    public var named: [FacePerson] { visibility?.filter(namedPeople, identifiedBy: \.id) ?? namedPeople }
    public var mergeCandidateCount: Int {
        guard let visibility, !visibility.revision.valid else { return mergeCandidates.count }
        return mergeCandidates.count(where: visibility.includes)
    }
    public internal(set) var progress: Double?
    /// False when no face work can go on: the photos that are left wait for something.
    package var searching = true
    package var finding: Bool { searching && progress != 1 }
    /// The library can no longer be confirmed: claim neither a running search nor a finished one.
    package mutating func suspendProgress() {
        searching = false
        progress = nil
    }
    public enum Availability: Equatable, Sendable {
        case pending, awaitingDownload, unavailable
        case insufficientStorage(requiredBytes: Int64?)
    }
    public internal(set) var availability: Availability
    public internal(set) var revision: MLNameRevision
    let contentID: UUID?

    init(
        _ people: [FacePerson], progress: Double?, availability: Availability = .pending,
        revision: MLNameRevision = MLNameRevision(), isAuthoritative: Bool = true, contentID: UUID? = nil
    ) {
        self.revision = revision
        self.contentID = contentID
        self.availability = availability
        self.progress = progress
        self.isAuthoritative = isAuthoritative
        mergeCandidates = Set(people.lazy.filter { !$0.isHidden && $0.photoCount > 0 }.map(\.id))
        hiddenPeople = people.filter { $0.isHidden && !$0.areDetailsUnreadable && $0.photoCount > 0 }
        namedPeople = people.filter { !$0.isHidden && $0.photoCount > 0 && $0.details.name != nil }
        visiblePeople =
            namedPeople
            + people.filter {
                !$0.isHidden && $0.details.name == nil && Self.showsPerson(photos: $0.photoCount, named: false)
            }
    }

    package func admitsMerge(_ id: FacePersonID) -> Bool {
        visibility?.includes(id) != false && (!isAuthoritative || mergeCandidates.contains(id))
    }

    static func showsPerson(photos: Int, named: Bool) -> Bool {
        photos > 0 && (named || photos >= SQLiteFaceStore.minimumPhotos)
    }
}

public struct PeopleSearchToken: Identifiable, Hashable, Sendable {
    package static let suggestionLimit = 8
    public let id: FacePersonID
    public let name: String
    public let cover: StoredFace?
}

public struct PeopleRead<Value: Sendable>: Sendable {
    private let value: Value
    public let revision: MLNameRevision
    public let isAuthoritative: Bool
    private let access: MLNameRevision?
    var visibility: PeopleVisibility?
    public var isRevoked: Bool { access?.valid == false }
    public var presented: Value? { isRevoked ? nil : value }
    public var current: Value? { revision.valid ? presented : nil }

    package func retainedMembers<Member>(identifiedBy id: (Member) -> FacePersonID) -> [Member]
    where Value == [Member] {
        guard let presented else { return [] }
        return visibility?.filter(presented, identifiedBy: id) ?? presented
    }

    init(_ value: Value, revision: MLNameRevision, isAuthoritative: Bool = true, access: MLNameRevision? = nil) {
        self.value = value
        self.revision = revision
        self.isAuthoritative = isAuthoritative
        self.access = access
    }
}

public struct PersonPhotos: Sendable {
    public let person: FacePerson?
    public let photos: Set<PhotoUID>
}

public enum PersonField: Sendable {
    case name(String?)
    case birthday(FaceBirthDate?)
    case contact(FaceContact?)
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
        case .contact(let contact):
            guard current.contact == old.contact else { throw FaceStoreError.changed }
            current.contact = contact
        case .cover(let cover):
            guard current.coverID == old.coverID else { throw FaceStoreError.changed }
            current.coverID = cover
        }
    }
}

public enum PersonEdit: Sendable {
    case update(FacePerson, [PersonField], face: FaceInPhoto? = nil)
    case hide(FacePerson, Bool, face: FaceInPhoto? = nil)
    case separate(FacePerson, Set<PhotoUID>)
    case separateFace(FacePerson, FaceInPhoto)
    case merge(
        [FacePerson], winner: FacePersonID, choices: FacePersonDetails?, progress: Progress? = nil,
        draft: PersonMergeDraft? = nil)
    case undo(PersonCorrection)
}

/// Changes typed or selected before a merge. The same transaction applies them only if every participant check
/// and conflict choice succeeds.
public struct PersonMergeDraft: Sendable {
    public let person: FacePersonID
    public let fields: [PersonField]
    public let face: FaceInPhoto?

    public init(person: FacePersonID, fields: [PersonField], face: FaceInPhoto? = nil) {
        self.person = person
        self.fields = fields
        self.face = face
    }

    public func applying(to person: FacePerson) throws -> FacePersonDetails {
        var details = person.details
        if person.id == self.person {
            for field in fields { try field.apply(to: &details, expecting: person.details) }
        }
        return details
    }
}

public struct PersonMergeProposal: Sendable {
    public let participants: [FacePerson]
    public let details: [FacePersonDetails]
    public let draft: PersonMergeDraft?
    public let nameChoices: Set<String>
    public let birthdayChoices: Set<FaceBirthDate>
    public let contactChoices: Set<FaceContact>
    public let coverChoices: Set<FaceID>

    public init(_ participants: [FacePerson], draft: PersonMergeDraft?) throws {
        self.participants = participants
        self.draft = draft
        details = try participants.map { try draft?.applying(to: $0) ?? $0.details }
        nameChoices = Set(details.compactMap(\.name))
        birthdayChoices = Set(details.compactMap(\.birthDate))
        contactChoices = Set(details.compactMap(\.contact))
        coverChoices = Set(details.compactMap(\.coverID))
    }

    package static func winner(in participants: [FacePerson]) -> FacePersonID? {
        participants.max(by: { $0.photoCount < $1.photoCount })?.id
    }

    public var needsChoice: Bool {
        nameChoices.count > 1 || birthdayChoices.count > 1 || contactChoices.count > 1 || coverChoices.count > 1
    }

    public func accepts(_ choice: FacePersonDetails) -> Bool {
        (try? resolved(choosing: choice)) != nil
    }

    /// An explicit choice resolves conflicting values. A sole value always survives.
    func resolved(choosing choices: FacePersonDetails?) throws -> FacePersonDetails {
        func resolve<Value: Hashable>(_ values: Set<Value>, _ choice: Value?) throws -> Value? {
            guard values.count > 1 else { return values.first }
            guard let choice, values.contains(choice) else { throw FaceStoreError.choiceRequired }
            return choice
        }
        return try FacePersonDetails(
            name: resolve(nameChoices, choices?.name),
            birthDate: resolve(birthdayChoices, choices?.birthDate),
            contact: resolve(contactChoices, choices?.contact),
            coverID: resolve(coverChoices, choices?.coverID))
    }
}
