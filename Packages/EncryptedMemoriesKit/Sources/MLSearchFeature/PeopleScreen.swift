import CoreTransferable
import DesignSystemCore
import MLSearchCore
import PhotosCore
import SwiftUI
import UniformTypeIdentifiers

private struct PersonDrag: Codable, Transferable {
    let source: UUID
    let person: Int64

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .data).visibility(.ownProcess)
    }
}

public struct PeopleScreen: View {
    @Bindable private var model: PeopleModel
    @Environment(\.dynamicTypeSize) private var size
    @State private var showsHidden = false
    @State private var gridGeometry = AlbumCoverGrid(width: 0)
    @State private var hiddenGeometry = AlbumCoverGrid(width: 0)
    @State private var dropTarget: FacePersonID?
    @State private var dragSource = UUID()
    private static let inset: CGFloat = 16
    @State private var selecting = false
    @State private var selection: [FacePersonID: FacePerson] = [:]
    @State private var dragged: FacePerson?
    private let thumbnail: PeopleThumbnail
    private let open: (FacePerson) -> Void
    private let openSettings: () -> Void
    private let search: MLSmartSearchController?
    @State private var network = NetworkMonitor.shared

    public init(
        model: PeopleModel, search: MLSmartSearchController?, thumbnail: @escaping PeopleThumbnail,
        openSettings: @escaping () -> Void, open: @escaping (FacePerson) -> Void
    ) {
        self.model = model
        self.search = search
        self.thumbnail = thumbnail
        self.open = open
        self.openSettings = openSettings
    }

    private var title: String { L10n.string("people.title") }
    private var hiddenTitle: String { L10n.string("people.hidden") }
    private var withdrawnSelection: Set<FacePersonID> {
        Set(selection.keys.filter { !model.admitsMerge($0) })
    }

    public var body: some View {
        let session = PeopleModel.sourceID(search)
        Group {
            if session == nil {
                ContentUnavailableView {
                    Label(title, systemImage: "person.2")
                } actions: {
                    Button(L10n.string("action.open_settings"), action: openSettings)
                }
            } else if let directory = model.directory {
                content(directory)
            } else if model.failed {
                ContentUnavailableView {
                    Label(L10n.string("people.unavailable"), systemImage: "person.2")
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(title)
        .onChange(of: session) {
            showsHidden = false
            selecting = false
            selection.removeAll()
            dragged = nil
        }
        .onChange(of: withdrawnSelection) { _, withdrawn in
            for id in withdrawn { selection[id] = nil }
        }
        .sheet(isPresented: $showsHidden) {
            NavigationStack {
                ScrollView {
                    Text(L10n.string("people.hidden_explanation")).foregroundStyle(.secondary)
                    grid(model.directory?.hidden ?? [], geometry: hiddenGeometry)
                }
                .scenePadding()
                .measuresAlbumCovers($hiddenGeometry)
                .navigationTitle(hiddenTitle)
                .overlay { UndoNoticeOverlay(notice: $model.notice) }
                .onChange(of: model.directory?.hidden.isEmpty) { _, empty in
                    if empty == true { showsHidden = false }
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
                    Button(L10n.string("duplicates.merge")) {
                        let participants = selection.values.filter { model.admitsMerge($0.id) }
                            .sorted { $0.id.rawValue < $1.id.rawValue }
                        selection.removeAll()
                        selecting = false
                        Task { await model.prepareMerge(participants) }
                    }
                    .disabled(selection.count - withdrawnSelection.count < 2)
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
                if directory.availability == .unavailable || (!directory.isAuthoritative && !network.isOnline) {
                    ContentUnavailableView {
                        Label(L10n.string("people.unavailable"), systemImage: "person.2")
                    }
                } else if directory.availability == .awaitingDownload && !network.isOnline && directory.visible.isEmpty
                {
                    ContentUnavailableView {
                        Label(L10n.string("people.offline"), systemImage: "wifi.slash")
                    } description: {
                        Text(L10n.string("people.offline_detail"))
                    }
                } else if case .insufficientStorage(let required) = directory.availability {
                    ContentUnavailableView {
                        Label(L10n.string("mlsearch.status_failed_space"), systemImage: "internaldrive")
                    } description: {
                        if let required {
                            let size = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
                            Text(L10n.string("mlsearch.space_required \(size)"))
                        }
                    } actions: {
                        Button(MLSmartSearchPresentation.productName, action: openSettings)
                    }
                } else if directory.visible.isEmpty && directory.finding {
                    progress(directory)
                } else if directory.visible.isEmpty {
                    let complete = directory.isAuthoritative && directory.progress == 1
                    ContentUnavailableView {
                        Label(complete ? L10n.string("people.empty") : title, systemImage: "person.2")
                    } description: {
                        Text(L10n.string("people.empty_detail"))
                    }
                }
                if !directory.visible.isEmpty && directory.named.isEmpty {
                    Text(L10n.string("people.first")).foregroundStyle(.secondary)
                }
                grid(directory.visible, geometry: gridGeometry)
                if !directory.visible.isEmpty && directory.finding,
                    directory.availability == .pending || directory.availability == .awaitingDownload
                {
                    progress(directory)
                }
                if !directory.hidden.isEmpty {
                    Button(hiddenTitle) { showsHidden = true }.accessibilityIdentifier("people.hidden")
                }
            }
            .padding(Self.inset)
        }
        .measuresAlbumCovers($gridGeometry)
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

    private func grid(_ people: [FacePerson], geometry: AlbumCoverGrid) -> some View {
        let large = size.isAccessibilitySize
        let columns =
            geometry.width >= 704 ? 6 : geometry.width >= 488 ? 4 : geometry.width > 0 && geometry.width < 304 ? 2 : 3
        return CollectionsGrid(
            grid: geometry, columns: large ? 1 : columns, spacing: 16, rowSpacing: 20,
            columnsAtFold: large ? 2 : 6, keepsOneColumnAtFold: large
        ) {
            ForEach(people, id: \.id, content: tile)
        }
    }

    @ViewBuilder private func tile(_ person: FacePerson) -> some View {
        let large = size.isAccessibilitySize
        let selected = selection[person.id] != nil
        let name = person.details.name ?? L10n.string("people.unnamed")
        let button = Button {
            if person.isHidden {
                Task { await model.changeVisibility(person) }
            } else if selecting {
                selection[person.id] = selected ? nil : person
            } else {
                open(person)
            }
        } label: {
            let layout = large ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 8))
            layout {
                PeoplePortrait(face: person.cover, name: person.details.name, thumbnail: thumbnail)
                    .frame(maxWidth: large ? 76 : 142)
                    .overlay {
                        if dropTarget == person.id { Circle().strokeBorder(.tint, lineWidth: 3) }
                    }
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
        .focusable()
        .accessibilityLabel(name)
        .accessibilityValue(L10n.string("albums.photo_count \(person.photoCount)"))
        .accessibilityHint(person.isHidden ? L10n.string("people.unhide") : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("people.person")
        .contextMenu { actions(person) }
        .accessibilityActions { actions(person) }
        #if os(macOS)
            .onKeyPress(.return) {
                guard !selecting, !person.isHidden else { return .ignored }
                model.openEditor(person)
                return .handled
            }
        #endif

        if !selecting && !person.isHidden {
            button.onDrag {
                let provider = NSItemProvider()
                let payload = PersonDrag(source: dragSource, person: person.id.rawValue)
                if let data = try? JSONEncoder().encode(payload) {
                    dragged = person
                    provider.registerDataRepresentation(
                        forTypeIdentifier: UTType.data.identifier, visibility: .ownProcess
                    ) {
                        completion in
                        completion(data, nil)
                        return nil
                    }
                }
                return provider
            } preview: {
                PeoplePortrait(face: person.cover, name: person.details.name, thumbnail: thumbnail)
                    .frame(width: 80, height: 80)
            }
            .dropDestination(for: PersonDrag.self) { values, _ in
                guard values.count == 1, let value = values.first, value.source == dragSource,
                    value.person != person.id.rawValue,
                    let source = dragged, source.id.rawValue == value.person
                else { return false }
                dragged = nil
                Task { await model.prepareMerge([source, person]) }
                return true
            } isTargeted: { isTargeted in
                if isTargeted { dropTarget = person.id } else if dropTarget == person.id { dropTarget = nil }
            }
        } else {
            button
        }
    }

    @ViewBuilder private func actions(_ person: FacePerson) -> some View {
        if !person.isHidden {
            Button(
                L10n.string(person.details.name == nil ? "people.add_name" : "people.rename"), systemImage: "pencil"
            ) { model.openEditor(person) }
            if model.canChooseMerge(for: person) {
                Button(L10n.string("people.merge_with"), systemImage: "person.2") {
                    Task { await model.chooseMerge(for: person) }
                }
            }
        }
        Button(
            person.isHidden ? L10n.string("people.unhide") : L10n.string("people.hide"),
            systemImage: person.isHidden ? "eye" : "eye.slash"
        ) { Task { await model.changeVisibility(person) } }
    }
}
