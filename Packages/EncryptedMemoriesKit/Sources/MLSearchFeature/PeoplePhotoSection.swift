import MLSearchCore
import PhotosCore
import SwiftUI

public struct PeoplePhotoSection: View {
    private let item: PhotoItem
    private let search: MLSmartSearchController?
    private let thumbnail: PeopleThumbnail
    private let picker: PickPersonContact?
    private let open: (FacePersonID) -> Void
    @Environment(\.dynamicTypeSize) private var size
    @State private var model = PeopleModel()
    @State private var result: (request: Request, faces: [FaceInPhoto])?

    private struct Request: Equatable {
        let source: ObjectIdentifier?
        let uid: PhotoUID
    }

    public init(
        item: PhotoItem, search: MLSmartSearchController?, thumbnail: @escaping PeopleThumbnail,
        picker: PickPersonContact? = nil, open: @escaping (FacePersonID) -> Void
    ) {
        self.item = item
        self.search = search
        self.thumbnail = thumbnail
        self.picker = picker
        self.open = open
    }

    private var source: MLSmartSearchController? {
        guard let search, search.snapshot.isEnabled, search.snapshot.removal == .none else { return nil }
        return search
    }

    public var body: some View {
        let request = Request(source: source.map(ObjectIdentifier.init), uid: item.uid)
        Group {
            if let result, result.request == request, !result.faces.isEmpty, request.source != nil {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.string("people.title")).font(.headline).accessibilityAddTraits(.isHeader)
                    if size.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 10) {
                            portraits(result.faces, horizontal: true)
                        }
                    } else {
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                portraits(result.faces, horizontal: false)
                            }
                        }
                    }
                }
            }
        }
        .task(id: request) { await follow(request, search: source) }
        .personSheets(model, thumbnail: thumbnail, picker: picker)
    }

    private func follow(_ request: Request, search: MLSmartSearchController?) async {
        result = nil
        model.bind(search)
        guard let search, let changes = await search.lifecycleActor.peopleChanges() else { return }
        for await _ in changes {
            let faces = (try? await search.lifecycleActor.people(in: item.uid)) ?? []
            guard !Task.isCancelled else { return }
            // Keep the face order within the two groups.
            result = (request, faces.filter { $0.details.name != nil } + faces.filter { $0.details.name == nil })
        }
    }

    private func portraits(_ faces: [FaceInPhoto], horizontal: Bool) -> some View {
        ForEach(faces, id: \.face.id) { face in
            let layout = horizontal ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 4))
            Button {
                if face.details.name != nil {
                    open(face.person)
                } else {
                    Task { await edit(face.person) }
                }
            } label: {
                layout {
                    PeoplePortrait(face: face.face, name: face.details.name, thumbnail: thumbnail)
                        .frame(width: 72, height: 72)
                    if let name = face.details.name {
                        VStack(alignment: horizontal ? .leading : .center, spacing: 2) {
                            Text(name)
                            if let label = age(face.details.birthDate) {
                                Text(label).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .lineLimit(horizontal ? nil : 2)
                    } else if horizontal {
                        Text(L10n.string("people.unnamed"))
                    }
                }
                .frame(maxWidth: horizontal ? .infinity : 112, alignment: horizontal ? .leading : .center)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(face.details.name ?? L10n.string("people.unnamed"))
            .accessibilityValue(age(face.details.birthDate) ?? "")
            .accessibilityIdentifier("people.photoFace")
            .contextMenu { remove(face) }
            .accessibilityActions { remove(face) }
        }
    }

    private func age(_ birthday: FaceBirthDate?) -> String? {
        guard item.captureTime > .distantPast, item.captureTime.timeIntervalSinceReferenceDate.isFinite,
            let value = birthday?.age(at: item.captureTime, in: .current)
        else { return nil }
        switch value {
        case .months(let months): return L10n.string("people.months \(months)")
        case .years(let years): return L10n.string("people.years \(years)")
        }
    }

    private func edit(_ id: FacePersonID) async {
        guard let source else { return }
        do {
            let person = try await source.lifecycleActor.person(id)
            guard self.source === source, !Task.isCancelled else { return }
            model.editing = person
            if person != nil { await model.refresh() }
        } catch {
            if self.source === source { model.editFailure = .changed }
        }
    }

    private func remove(_ face: FaceInPhoto) -> some View {
        Button(
            face.details.name.map { L10n.string("people.remove_named \($0)") } ?? L10n.string("people.remove"),
            systemImage: "person.crop.circle.badge.minus"
        ) {
            Task {
                guard let source else { return }
                do {
                    let person = try await source.lifecycleActor.person(face.person)
                    guard self.source === source, !Task.isCancelled, let person else { return }
                    await model.separate([item.uid], from: person)
                } catch {
                    if self.source === source { model.editFailure = .changed }
                }
            }
        }
    }
}
