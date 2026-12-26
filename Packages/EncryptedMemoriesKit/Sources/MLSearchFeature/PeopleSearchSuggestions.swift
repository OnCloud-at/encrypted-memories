import MLSearchCore
import Observation
import PhotosCore
import SwiftUI

public struct PeopleSearchToken: Identifiable, Hashable, Sendable {
    public let id: FacePersonID
    public let name: String
    public let cover: StoredFace?
}

@MainActor @Observable
public final class PeopleSearchSuggestions {
    private var people: [FacePerson] = []
    private var source: ObjectIdentifier?

    public init() {}

    public static func sourceID(_ search: MLSmartSearchController?) -> ObjectIdentifier? {
        guard let search, search.snapshot.isEnabled, search.snapshot.removal == .none else { return nil }
        return ObjectIdentifier(search)
    }

    public func follow(_ search: MLSmartSearchController?) async {
        let id = Self.sourceID(search)
        if source != id { people = [] }
        source = id
        guard id != nil, let search, let changes = await search.lifecycleActor.peopleChanges() else { return }
        for await _ in changes {
            let directory = try? await search.lifecycleActor.peopleDirectory()
            guard !Task.isCancelled, source == id, Self.sourceID(search) == id else { return }
            people = directory?.named ?? []
            try? await Task.sleep(for: SmartCollectionModel.refreshInterval)
        }
    }

    public func matching(_ text: String, search: MLSmartSearchController?) -> [PeopleSearchToken] {
        guard let id = Self.sourceID(search), id == source else { return [] }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Array(
            people.lazy.compactMap { person -> PeopleSearchToken? in
                guard person.photoCount > 0, let name = person.details.name,
                    query.isEmpty || name.localizedStandardContains(query)
                else { return nil }
                return PeopleSearchToken(id: person.id, name: name, cover: person.cover)
            }.prefix(8))
    }
}

public struct PeopleSearchChoices: View {
    private let people: [PeopleSearchToken]
    private let thumbnail: PeopleThumbnail
    private let select: (PeopleSearchToken) -> Void

    public init(
        _ people: [PeopleSearchToken], thumbnail: @escaping PeopleThumbnail,
        select: @escaping (PeopleSearchToken) -> Void
    ) {
        self.people = people
        self.thumbnail = thumbnail
        self.select = select
    }

    public var body: some View {
        if !people.isEmpty {
            Section(L10n.string("people.title")) {
                ForEach(people) { person in
                    Button {
                        select(person)
                    } label: {
                        HStack(spacing: 10) {
                            PeoplePortrait(face: person.cover, name: person.name, thumbnail: thumbnail)
                                .frame(width: 44, height: 44)
                            Text(person.name)
                        }
                    }
                    .accessibilityIdentifier("people.searchSuggestion")
                }
            }
        }
    }
}
