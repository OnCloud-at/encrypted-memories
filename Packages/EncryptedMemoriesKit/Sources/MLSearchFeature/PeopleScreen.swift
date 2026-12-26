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

private struct PeopleFold: Equatable {
    let leading: CGFloat
    let trailing: CGFloat
    let gap: CGFloat
}

private struct PeopleGridWidth: Equatable {
    var width: CGFloat = 0
    var fold: PeopleFold?

    var columns: Int {
        if width >= 704 { return 6 }
        if width >= 488 { return 4 }
        if width > 0 && width < 304 { return 2 }
        return 3
    }
}

public struct PeopleScreen: View {
    @Bindable private var model: PeopleModel
    @Environment(\.dynamicTypeSize) private var size
    @State private var showsHidden = false
    @State private var gridWidth = PeopleGridWidth()
    private var fold: PeopleFold? { gridWidth.fold }
    @State private var dropTarget: FacePersonID?
    @State private var dragSource = UUID()
    private static let inset: CGFloat = 16
    @State private var selecting = false
    @State private var selection: [FacePersonID] = []
    private let thumbnail: PeopleThumbnail
    private let open: (FacePerson) -> Void
    private let openSettings: () -> Void
    @State private var network = NetworkMonitor.shared

    public init(
        model: PeopleModel, thumbnail: @escaping PeopleThumbnail,
        openSettings: @escaping () -> Void, open: @escaping (FacePerson) -> Void
    ) {
        self.model = model
        self.thumbnail = thumbnail
        self.open = open
        self.openSettings = openSettings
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
                overviewGrid(directory.visible)
                if !directory.visible.isEmpty && directory.progress != 1,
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
        .onGeometryChange(for: PeopleGridWidth.self) { geometry in
            var result = PeopleGridWidth(width: geometry.size.width)
            if let band = geometry.activeDivisions.verticalFold {
                let left = band.minX - Self.inset
                let right = geometry.size.width - band.maxX - Self.inset
                if left >= 176, right >= 176 {
                    result.fold = PeopleFold(leading: left, trailing: right, gap: band.width)
                }
            }
            return result
        } action: {
            gridWidth = $0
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

    @ViewBuilder private func overviewGrid(_ people: [FacePerson]) -> some View {
        if let fold, !size.isAccessibilitySize {
            LazyVStack(alignment: .leading, spacing: 20) {
                ForEach(0..<((people.count + 5) / 6), id: \.self) { row in
                    HStack(alignment: .top, spacing: fold.gap) {
                        splitRow(people, start: row * 6, width: fold.leading, inset: .trailing)
                        splitRow(people, start: row * 6 + 3, width: fold.trailing, inset: .leading)
                    }
                }
            }
        } else {
            grid(people)
                .frame(maxWidth: size.isAccessibilitySize ? fold?.leading ?? .infinity : .infinity)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func splitRow(_ people: [FacePerson], start: Int, width: CGFloat, inset: Edge.Set) -> some View {
        let end = min(start + 3, people.count)
        let side = (width - 44) / 3
        return HStack(alignment: .top, spacing: 16) {
            if start < end {
                ForEach(people[start..<end], id: \.id) { person in
                    tile(person).frame(width: side)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(inset, 12)
        .frame(width: width)
    }

    private func grid(_ people: [FacePerson]) -> some View {
        let large = size.isAccessibilitySize
        let columns = Array(
            repeating: GridItem(.flexible(), spacing: 16), count: large ? 1 : gridWidth.columns)
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
            ForEach(people, id: \.id, content: tile)
        }
    }

    @ViewBuilder private func tile(_ person: FacePerson) -> some View {
        let large = size.isAccessibilitySize
        let selected = selection.contains(person.id)
        let name = person.details.name ?? L10n.string("people.unnamed")
        let button = Button {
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
        .accessibilityValue(L10n.string("people.photos \(person.photoCount)"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("people.person")
        .contextMenu { actions(person) }
        .accessibilityActions { actions(person) }
        #if os(macOS)
            .onKeyPress(.return) {
                guard !selecting, !person.isHidden else { return .ignored }
                model.editing = person
                return .handled
            }
        #endif

        if !selecting && !person.isHidden {
            button.draggable(PersonDrag(source: dragSource, person: person.id.rawValue))
                .dropDestination(for: PersonDrag.self) { values, _ in
                    guard values.count == 1, let value = values.first, value.source == dragSource,
                        value.person != person.id.rawValue,
                        let source = model.directory?.visible.first(where: { $0.id.rawValue == value.person })
                    else { return false }
                    model.prepareMerge([source, person])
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
