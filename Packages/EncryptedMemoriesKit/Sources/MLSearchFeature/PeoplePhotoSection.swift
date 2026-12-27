import MLSearchCore
import PhotosCore
import SwiftUI

public struct PeoplePhotoSection: View {
    private let item: PhotoItem
    private let search: MLSmartSearchController?
    private let thumbnail: PeopleThumbnail
    private let picker: PickPersonContact
    private let open: (FacePersonID) -> Void
    @Environment(\.dynamicTypeSize) private var size
    @State private var model = PeopleModel()
    @State private var result: (request: Request, faces: PeopleRead<[FaceInPhoto]>)?
    @State private var readFailed = false

    private struct Request: Equatable {
        let source: ObjectIdentifier?
        let uid: PhotoUID
    }

    public init(
        item: PhotoItem, search: MLSmartSearchController?, thumbnail: @escaping PeopleThumbnail,
        picker: @escaping PickPersonContact, open: @escaping (FacePersonID) -> Void
    ) {
        self.item = item
        self.search = search
        self.thumbnail = thumbnail
        self.picker = picker
        self.open = open
    }

    private var source: MLSmartSearchController? {
        guard PeopleModel.sourceID(search) != nil else { return nil }
        return search
    }

    public var body: some View {
        let request = Request(source: source.map(ObjectIdentifier.init), uid: item.uid)
        let faces = result?.request == request ? result?.faces.retainedMembers(identifiedBy: \.person) ?? [] : []
        VStack(alignment: .leading) {
            if !faces.isEmpty, request.source != nil {
                let ordered = faces.filter { $0.details.name != nil } + faces.filter { $0.details.name == nil }
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.string("people.title")).font(.headline).accessibilityAddTraits(.isHeader)
                    if size.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 10) {
                            portraits(ordered, horizontal: true)
                        }
                    } else {
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                portraits(ordered, horizontal: false)
                            }
                        }
                    }
                }
            } else if readFailed, request.source != nil {
                Text(L10n.string("people.unavailable")).foregroundStyle(.secondary)
            }
        }
        .padding(.top, request.source != nil && (!faces.isEmpty || readFailed) ? sectionSpacing : 0)
        .task(id: request) { await follow(request, search: source) }
        .personSheets(model, thumbnail: thumbnail, picker: picker)
    }

    private var sectionSpacing: CGFloat {
        #if os(macOS)
            18
        #else
            24
        #endif
    }

    private func follow(_ request: Request, search: MLSmartSearchController?) async {
        guard !Task.isCancelled else { return }
        result = nil
        readFailed = false
        model.closeEditor()
        model.bind(search)
        guard let search, let changes = await search.lifecycleActor.peopleChanges() else { return }
        for await _ in changes {
            guard model.isCurrent(search), !Task.isCancelled else { return }
            do {
                if result?.faces.revision.valid != true {
                    let read = try await search.lifecycleActor.photoPeople(request.uid)
                    guard model.isCurrent(search), !Task.isCancelled else { return }
                    if read.isAuthoritative, read.current != nil {
                        result = (request, read)
                        readFailed = false
                    }
                }
                if model.editing != nil { await model.refresh() }
            } catch {
                guard model.isCurrent(search), !Task.isCancelled else { return }
                if error as? FaceStoreError != .changed { readFailed = true }
            }
        }
    }

    private func portraits(_ faces: [FaceInPhoto], horizontal: Bool) -> some View {
        ForEach(faces, id: \.face.id) { face in
            let layout = horizontal ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 4))
            let name = face.details.name
            let ageLabel = age(face.details.birthday)
            Button {
                if name != nil {
                    open(face.person)
                } else {
                    Task { await model.openEditor(for: face) }
                }
            } label: {
                layout {
                    PeoplePortrait(face: face.face, name: name, thumbnail: thumbnail)
                        .frame(width: 72, height: 72)
                    if name != nil || ageLabel != nil || horizontal {
                        VStack(alignment: horizontal ? .leading : .center, spacing: 2) {
                            Text(name ?? L10n.string("people.unnamed"))
                            if let ageLabel {
                                Text(ageLabel).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .lineLimit(horizontal ? nil : 2)
                    }
                }
                .frame(maxWidth: horizontal ? .infinity : 112, alignment: horizontal ? .leading : .center)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(name ?? L10n.string("people.unnamed"))
            .accessibilityValue(ageLabel ?? "")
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

    private func remove(_ face: FaceInPhoto) -> some View {
        Button(
            face.details.name.map { L10n.string("people.remove_named \($0)") } ?? L10n.string("people.remove"),
            systemImage: "person.crop.circle.badge.minus"
        ) {
            Task { await model.separate(face) }
        }
    }
}
