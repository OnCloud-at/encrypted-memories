import MLSearchCore
import Observation
import PhotosCore
import SwiftUI

@MainActor @Observable
public final class PeopleSearchSuggestions {
    public struct Request: Equatable {
        private let source: ObjectIdentifier
        let query: String
        let selected: FacePersonID?

        @MainActor public init?(_ query: String, selected: FacePersonID?, search: MLSmartSearchController?) {
            guard let source = PeopleModel.sourceID(search) else { return nil }
            self.source = source
            self.query = selected == nil ? query.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            self.selected = selected
        }
    }

    private var request: Request?
    private var result: PeopleRead<[PeopleSearchToken]>?

    public init() {}

    public func follow(_ request: Request?, search: MLSmartSearchController?) async {
        guard !Task.isCancelled else { return }
        if self.request != request { result = nil }
        self.request = request
        guard let request, let search, let changes = await search.lifecycleActor.peopleChanges() else { return }
        for await _ in changes {
            guard !Task.isCancelled, self.request == request else { return }
            if result?.current == nil {
                let read = try? await search.lifecycleActor.peopleSearchSuggestions(
                    query: request.query, selected: request.selected)
                guard !Task.isCancelled, self.request == request else { return }
                result = read
                // New analysis can signal repeatedly while a search field is open.
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    public func label(for token: PeopleSearchToken, search: MLSmartSearchController?) -> String {
        if request == Request("", selected: token.id, search: search),
            let value = result?.current?.first
        {
            return value.name
        }
        return L10n.string("people.title")
    }

    public func matching(_ text: String, search: MLSmartSearchController?) -> [PeopleSearchToken] {
        guard request == Request(text, selected: nil, search: search) else { return [] }
        return result?.current ?? []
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
