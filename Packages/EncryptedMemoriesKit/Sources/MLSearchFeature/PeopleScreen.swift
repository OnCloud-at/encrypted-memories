import DesignSystemCore
import MLSearchCore
import PhotosCore
import SwiftUI

public struct PeopleScreen: View {
    @Bindable private var model: PeopleModel
    @Environment(\.dynamicTypeSize) private var size
    @State private var showsHidden = false
    @State private var selecting = false
    @State private var selection: [FacePersonID] = []
    private let thumbnail: PeopleThumbnail
    private let open: (FacePerson) -> Void

    public init(model: PeopleModel, thumbnail: @escaping PeopleThumbnail, open: @escaping (FacePerson) -> Void) {
        self.model = model
        self.thumbnail = thumbnail
        self.open = open
    }

    private var title: String { L10n.string("people.title") }
    private var hiddenTitle: String { L10n.string("people.hidden") }

    public var body: some View {
        Group {
            if model.failed {
                ContentUnavailableView {
                    Label(L10n.string("people.unavailable"), systemImage: "person.2")
                }
            } else if let directory = model.directory {
                content(directory)
            } else {
                ProgressView().accessibilityLabel(L10n.string("people.finding"))
            }
        }
        .navigationTitle(title)
        .sheet(isPresented: $showsHidden) {
            NavigationStack {
                ScrollView {
                    Text(L10n.string("people.hidden_explanation")).foregroundStyle(.secondary)
                    grid(model.directory?.hidden ?? [])
                }
                .scenePadding()
                .navigationTitle(hiddenTitle)
                .overlay { UndoNoticeOverlay(notice: $model.notice) }
                .onChange(of: model.directory?.hidden.isEmpty) { _, empty in
                    if empty != false { showsHidden = false }
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.string("action.done")) { showsHidden = false }
                    }
                }
            }
        }
        .toolbar {
            if selecting {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("action.cancel")) {
                        selecting = false
                        selection.removeAll()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.string("people.merge")) {
                        let people = model.directory?.visible ?? []
                        model.prepareMerge(selection.compactMap { id in people.first { $0.id == id } })
                        selection.removeAll()
                        selecting = false
                    }
                    .disabled(selection.count < 2)
                }
            } else if (model.directory?.visible.count ?? 0) > 1 {
                ToolbarItem(placement: .primaryAction) {
                    Button(L10n.string("action.select")) { selecting = true }
                }
            }
        }
    }

    private func content(_ directory: PeopleDirectory) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                if directory.availability == .unavailable && directory.visible.isEmpty {
                    ContentUnavailableView {
                        Label(L10n.string("people.unavailable"), systemImage: "person.2")
                    }
                } else if directory.availability == .offline && directory.visible.isEmpty {
                    ContentUnavailableView {
                        Label(L10n.string("people.offline"), systemImage: "wifi.slash")
                    } description: {
                        Text(L10n.string("people.offline_detail"))
                    }
                } else if directory.visible.isEmpty && directory.progress != 1 {
                    progress(directory)
                } else if directory.visible.isEmpty {
                    ContentUnavailableView {
                        Label(L10n.string("people.empty"), systemImage: "person.2")
                    } description: {
                        Text(L10n.string("people.empty_detail"))
                    }
                }
                if !directory.visible.isEmpty && directory.named.isEmpty {
                    Text(L10n.string("people.first")).foregroundStyle(.secondary)
                }
                grid(directory.visible)
                if !directory.visible.isEmpty && directory.availability == .pending && directory.progress != 1 {
                    progress(directory)
                }
                if !directory.hidden.isEmpty {
                    Button(hiddenTitle) { showsHidden = true }.accessibilityIdentifier("people.hidden")
                }
            }
            .scenePadding()
        }
    }

    private func progress(_ directory: PeopleDirectory) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.string("people.finding")).font(.headline)
            if let fraction = directory.progress {
                ProgressView(value: fraction) {
                    Text(fraction.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down)))
                }
            }
            if directory.visible.isEmpty {
                Text(L10n.string("people.finding_detail")).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func grid(_ people: [FacePerson]) -> some View {
        let large = size.isAccessibilitySize
        let columns = [GridItem(large ? .flexible() : .adaptive(minimum: 94, maximum: 142), spacing: 16)]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
            ForEach(people, id: \.id) { person in
                let selected = selection.contains(person.id)
                let name = person.details.name ?? L10n.string("people.unnamed")
                Button {
                    if person.isHidden {
                        Task { await model.changeVisibility(person) }
                    } else if selecting {
                        if selected { selection.removeAll { $0 == person.id } } else { selection.append(person.id) }
                    } else {
                        open(person)
                    }
                } label: {
                    let layout = large ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 8))
                    layout {
                        PeoplePortrait(face: person.cover, name: person.details.name, thumbnail: thumbnail)
                            .frame(maxWidth: large ? 76 : 142)
                            .overlay(alignment: .bottomTrailing) {
                                if selecting {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .font(.title2).foregroundStyle(.tint).background(.background, in: Circle())
                                }
                            }
                        if large || person.details.name != nil { Text(name).lineLimit(large ? nil : 2) }
                        if person.isHidden { Text(L10n.string("people.unhide")).foregroundStyle(.tint) }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(name)
                .accessibilityValue(L10n.string("people.photos \(person.photoCount)"))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("people.person")
                .contextMenu { actions(person) }
                .accessibilityActions { actions(person) }
            }
        }
    }

    @ViewBuilder private func actions(_ person: FacePerson) -> some View {
        if !person.isHidden {
            Button(L10n.string("people.rename"), systemImage: "pencil") { model.editing = person }
            Button(L10n.string("people.merge_with"), systemImage: "person.2") {
                Task { await model.chooseMerge(for: person) }
            }
        }
        Button(
            person.isHidden ? L10n.string("people.unhide") : L10n.string("people.hide"),
            systemImage: person.isHidden ? "eye" : "eye.slash"
        ) { Task { await model.changeVisibility(person) } }
    }
}
