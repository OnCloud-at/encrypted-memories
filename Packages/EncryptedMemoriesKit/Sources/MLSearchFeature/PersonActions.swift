import DesignSystemCore
import MLSearchCore
import PhotosCore
import SwiftUI

private struct PeopleRoute: Equatable {
    var controller: ObjectIdentifier?
    var person: Int64?
}

public extension View {
    func followPeople(
        _ model: PeopleModel, route: PhotoFilter?, search: MLSmartSearchController?, closeDetail: @escaping () -> Void
    ) -> some View {
        let open = route == .people || route?.personID != nil
        let source = open && search?.snapshot.isEnabled == true ? search : nil
        let key = PeopleRoute(controller: source.map(ObjectIdentifier.init), person: route?.personID)
        return task(id: key) {
            await model.follow(source, person: key.person)
        }
        .onChange(of: model.shouldCloseDetail) { _, close in
            if close { closeDetail() }
        }
    }
}

public struct PersonTitle: View {
    private let model: PeopleModel

    public init(model: PeopleModel) { self.model = model }

    public var body: some View {
        if let person = model.selected {
            Button {
                model.editing = person
            } label: {
                HStack(spacing: 4) {
                    Text(model.title).font(.headline).lineLimit(1)
                    Image(systemName: "chevron.down.circle.fill").foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel(model.title)
            .accessibilityValue(L10n.string("people.photos \(person.photoCount)"))
            .accessibilityIdentifier("people.edit")
        }
    }
}

public struct PersonPhotoAction {
    public let title: String
    public let systemImage: String
    public let perform: @MainActor () async -> Bool
}

extension PeopleModel {
    public func actions(for selection: Set<PhotoUID>) -> [PersonPhotoAction] {
        guard !selection.isEmpty, let person = selected, !isSaving else { return [] }
        var result = [
            PersonPhotoAction(title: removeTitle, systemImage: "person.crop.circle.badge.minus") {
                guard self.selected == person else { return false }
                return await self.separate(selection)
            }
        ]
        if selection.count == 1, let photo = selection.first {
            result.append(
                PersonPhotoAction(title: L10n.string("people.set_cover"), systemImage: "person.crop.square") {
                    guard self.selected == person else { return false }
                    return await self.setCover(photo)
                })
        }
        return result
    }
}

public struct PersonPhotoActions: View {
    let model: PeopleModel
    let selection: Set<PhotoUID>
    let completed: () -> Void

    public init(model: PeopleModel, selection: Set<PhotoUID>, completed: @escaping () -> Void) {
        self.model = model
        self.selection = selection
        self.completed = completed
    }

    public var body: some View {
        Menu {
            ForEach(model.actions(for: selection), id: \.systemImage) { action in
                Button(action.title, systemImage: action.systemImage) {
                    Task { if await action.perform() { completed() } }
                }
            }
        } label: {
            Label(L10n.string("people.title"), systemImage: "person.crop.circle")
        }
        .disabled(selection.isEmpty || model.isSaving || model.selected == nil)
        .accessibilityIdentifier("people.photoActions")
    }
}
