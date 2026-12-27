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
    private var directory: PeopleDirectory?
    private var source: ObjectIdentifier?

    public init() {}

    public func follow(_ search: MLSmartSearchController?) async {
        let id = PeopleModel.sourceID(search)
        if source != id { directory = nil }
        source = id
        guard id != nil, let search, let changes = await search.lifecycleActor.peopleChanges() else { return }
        for await _ in changes {
            let read = try? await search.lifecycleActor.peopleDirectory()
            guard !Task.isCancelled, source == id, PeopleModel.sourceID(search) == id else { return }
            directory = read
        }
    }

    public func label(for token: PeopleSearchToken, search: MLSmartSearchController?) -> String {
        if let id = PeopleModel.sourceID(search), id == source, let directory, directory.revision.valid,
            let person = directory.named.first(where: { $0.id == token.id }), let name = person.details.name
        {
            return name
        }
        // Keep the ID as a search restriction while a removed name is no longer displayed.
        return L10n.string("people.title")
    }

    public func matching(_ text: String, search: MLSmartSearchController?) -> [PeopleSearchToken] {
        guard let id = PeopleModel.sourceID(search), id == source, let directory, directory.revision.valid else {
            return []
        }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Array(
            directory.named.lazy.compactMap { person -> PeopleSearchToken? in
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
