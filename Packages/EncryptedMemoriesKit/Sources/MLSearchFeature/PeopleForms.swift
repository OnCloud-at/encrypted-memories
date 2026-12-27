import DesignSystemCore
import Foundation
import MLSearchCore
import PhotosCore
import SwiftUI

public typealias PickPersonContact = (@escaping (String, FaceBirthDate?, String) -> Void) -> AnyView

private struct PersonForm: View {
    let person: FacePerson
    @Bindable var model: PeopleModel
    let thumbnail: PeopleThumbnail
    let picker: PickPersonContact?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: FacePersonDetails
    @State private var baseline: FacePersonDetails
    @State private var showPicker = false

    init(person: FacePerson, model: PeopleModel, thumbnail: @escaping PeopleThumbnail, picker: PickPersonContact?) {
        self.person = person
        self.model = model
        self.thumbnail = thumbnail
        self.picker = picker
        _draft = State(initialValue: person.details)
        _baseline = State(initialValue: person.details)
    }

    private var fields: [PersonField] {
        var result: [PersonField] = []
        if draft.name != baseline.name { result.append(.name(draft.name)) }
        if draft.birthDate != baseline.birthDate { result.append(.birthday(draft.birthDate)) }
        if draft.contactIdentifier != baseline.contactIdentifier {
            result.append(.contact(draft.contactIdentifier))
        }
        return result
    }

    private var mergeDraft: PersonMergeDraft {
        PersonMergeDraft(person: person.id, fields: fields, face: model.editingFace)
    }

    private var suggestions: [FacePerson] {
        let term = draft.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !term.isEmpty else { return [] }
        return Array(
            (model.directory?.named ?? []).lazy.filter {
                $0.id != person.id && $0.details.name?.localizedStandardContains(term) == true
            }.prefix(8))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(
                        L10n.string("albums.name_label"),
                        text: Binding(
                            get: { draft.name ?? "" }, set: { draft.name = $0 })
                    )
                    .accessibilityIdentifier("people.name")
                    ForEach(suggestions, id: \.id) { other in
                        Button {
                            model.prepareMerge([person, other], draft: mergeDraft)
                        } label: {
                            HStack {
                                PeoplePortrait(face: other.cover, name: other.details.name, thumbnail: thumbnail)
                                    .frame(width: 48, height: 48)
                                Label(other.details.name ?? "", systemImage: "person.2.arrow.trianglehead.clockwise")
                            }
                        }
                    }
                } footer: {
                    Text(L10n.string("people.name_footer"))
                }
                Section(L10n.string("people.birthday")) {
                    if draft.birthDate != nil {
                        DatePicker(
                            L10n.string("people.birthday"), selection: birthday,
                            in: ...Date.now, displayedComponents: .date)
                        Button(L10n.string("people.remove_birthday")) { draft.birthDate = nil }
                    } else {
                        Button(L10n.string("albums.add_photos_confirm")) { birthday.wrappedValue = .now }
                    }
                }
                if picker != nil || draft.contactIdentifier != nil {
                    Section {
                        if let picker {
                            Button(L10n.string("people.contacts")) { showPicker = true }
                                .sheet(isPresented: $showPicker) {
                                    picker { name, birth, id in
                                        if !name.isEmpty { draft.name = name }
                                        if let birth { draft.birthDate = birth }
                                        draft.contactIdentifier = id
                                        showPicker = false
                                    }
                                }
                        }
                        if draft.contactIdentifier != nil {
                            Button(L10n.string("people.unlink")) { draft.contactIdentifier = nil }
                        }
                    }
                }
                Section {
                    if model.canChooseMerge(for: person) {
                        Button(L10n.string("people.merge_with")) {
                            Task { await model.chooseMerge(for: person, draft: mergeDraft) }
                        }
                    }
                    Button(L10n.string("backup.failed_item_dismiss")) {
                        Task { await model.changeVisibility(person, face: model.editingFace) }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(L10n.string(person.details.name == nil ? "people.add_name" : "people.rename"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("action.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.string("action.done")) {
                        Task { await model.save(.update(person, fields, face: model.editingFace)) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        fields.isEmpty || model.isSaving || person.areDetailsUnreadable || !model.editingAvailable
                    )
                    .accessibilityIdentifier("people.save")
                }
            }
        }
        .onChange(of: person.details) { _, current in
            if draft.name == baseline.name { draft.name = current.name }
            if draft.birthDate == baseline.birthDate { draft.birthDate = current.birthDate }
            if draft.contactIdentifier == baseline.contactIdentifier {
                draft.contactIdentifier = current.contactIdentifier
            }
            baseline = current
        }
        .modifier(PeopleMergeSheets(model: model, thumbnail: thumbnail, enabled: true))
    }

    private var birthday: Binding<Date> {
        let calendar = Calendar(identifier: .gregorian)
        return Binding {
            guard let date = draft.birthDate else { return .now }
            return calendar.date(from: DateComponents(year: date.year, month: date.month, day: date.day)) ?? .now
        } set: { value in
            let components = calendar.dateComponents([.year, .month, .day], from: value)
            if let year = components.year, let month = components.month, let day = components.day {
                draft.birthDate = FaceBirthDate(year: year, month: month, day: day)
            }
        }
    }
}

private struct MergeChoices: View {
    @Bindable var model: PeopleModel
    let proposal: PersonMergeProposal
    let thumbnail: PeopleThumbnail
    @State private var choices = FacePersonDetails()

    var body: some View {
        NavigationStack {
            Form {
                ForEach(Array(proposal.participants.enumerated()), id: \.element.id) { index, person in
                    let details = proposal.details[index]
                    Section {
                        PeoplePortrait(face: person.cover, name: details.name, thumbnail: thumbnail)
                            .frame(width: 72, height: 72)
                        choice(\.name, details, proposal.nameChoices, title: details.name ?? "")
                        if let birth = details.birthDate {
                            let date = Calendar(identifier: .gregorian).date(
                                from: DateComponents(year: birth.year, month: birth.month, day: birth.day))
                            choice(
                                \.birthDate, details, proposal.birthdayChoices,
                                title: date?.formatted(date: .long, time: .omitted) ?? "")
                        }
                        choice(
                            \.contactIdentifier, details, proposal.contactChoices,
                            title: details.name ?? L10n.string("people.contact"))
                        choice(\.coverID, details, proposal.coverChoices, title: L10n.string("people.cover"))
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(L10n.string("people.choose_details"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("action.cancel")) { model.cancelMergeChoice() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.string("duplicates.merge")) { Task { await model.merge(proposal, choices: choices) } }
                        .disabled(!proposal.accepts(choices) || model.isSaving)
                }
            }
        }
        .interactiveDismissDisabled(model.isSaving)
    }

    @ViewBuilder private func choice<T: Hashable>(
        _ key: WritableKeyPath<FacePersonDetails, T?>, _ details: FacePersonDetails, _ values: Set<T>, title: String
    ) -> some View {
        if values.count > 1, let value = details[keyPath: key] {
            Button {
                choices[keyPath: key] = value
            } label: {
                Label(title, systemImage: choices[keyPath: key] == value ? "checkmark.circle.fill" : "circle")
            }
        }
    }
}

private struct PeopleMergeSheets: ViewModifier {
    @Bindable var model: PeopleModel
    let thumbnail: PeopleThumbnail
    let enabled: Bool

    private var hasPicker: Binding<Bool> {
        Binding(get: { enabled && model.merging != nil }, set: { if !$0 && enabled { model.merging = nil } })
    }

    private var hasChoices: Binding<Bool> {
        Binding(get: { enabled && model.proposal != nil }, set: { if !$0 && enabled { model.cancelMergeChoice() } })
    }

    func body(content: Content) -> some View {
        content.sheet(isPresented: hasPicker) {
            NavigationStack {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 88))], alignment: .leading, spacing: 16) {
                        ForEach(model.candidates, id: \.id) { other in
                            Button {
                                if let person = model.merging {
                                    model.prepareMerge([person, other], draft: model.mergeDraft)
                                }
                            } label: {
                                VStack {
                                    PeoplePortrait(face: other.cover, name: other.details.name, thumbnail: thumbnail)
                                    Text(other.details.name ?? L10n.string("people.unnamed"))
                                }
                            }.buttonStyle(.plain)
                        }
                    }.padding()
                }
                .navigationTitle(L10n.string("people.merge_with"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.string("action.cancel")) { model.merging = nil }
                    }
                }
            }
            .sheet(isPresented: hasChoices) { choices }
            .safeAreaInset(edge: .bottom) { progress }
        }
        .sheet(
            isPresented: Binding(
                get: { model.merging == nil && hasChoices.wrappedValue },
                set: { hasChoices.wrappedValue = $0 })
        ) { choices }
    }

    @ViewBuilder private var choices: some View {
        if let proposal = model.proposal {
            MergeChoices(model: model, proposal: proposal, thumbnail: thumbnail)
                .safeAreaInset(edge: .bottom) { progress }
        }
    }

    @ViewBuilder private var progress: some View {
        if let progress = model.mergeProgress {
            ProgressView(progress).accessibilityLabel(L10n.string("duplicates.merge")).padding()
        }
    }
}

private struct PersonSheets: ViewModifier {
    @Bindable var model: PeopleModel
    let thumbnail: PeopleThumbnail
    let picker: PickPersonContact?
    @Environment(\.undoManager) private var undoManager

    private var failure: String {
        switch model.editFailure {
        case .changed, .invalidFace: L10n.string("people.changed")
        case .incompatibleDetails: L10n.string("people.incompatible")
        default: L10n.string("people.failed")
        }
    }

    private func presented<T>(_ key: ReferenceWritableKeyPath<PeopleModel, T?>) -> Binding<Bool> {
        Binding(get: { model[keyPath: key] != nil }, set: { if !$0 { model[keyPath: key] = nil } })
    }

    @ViewBuilder private var mergeProgress: some View {
        if let progress = model.mergeProgress, !progress.isFinished {
            ProgressView(progress)
                .progressViewStyle(.linear)
                .accessibilityLabel(L10n.string("duplicates.merge"))
                .padding()
                .background(.regularMaterial)
        }
    }

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) { if model.proposal == nil { mergeProgress } }
            .overlay { UndoNoticeOverlay(notice: $model.notice) }
            .onChange(of: model.notice) { _, notice in
                undoManager?.removeAllActions(withTarget: model)
                if let notice {
                    undoManager?.registerUndo(withTarget: model) { target in
                        MainActor.assumeIsolated {
                            guard target.notice == notice else { return }
                            if notice.canUndo() { notice.undo() }
                        }
                    }
                }
            }
            .onDisappear { undoManager?.removeAllActions(withTarget: model) }
            .sheet(isPresented: presented(\.editing)) {
                if let person = model.editing {
                    PersonForm(person: person, model: model, thumbnail: thumbnail, picker: picker)
                        .alert(failure, isPresented: presented(\.editFailure)) {}
                }
            }
            .modifier(PeopleMergeSheets(model: model, thumbnail: thumbnail, enabled: model.editing == nil))
            .alert(
                failure,
                isPresented: Binding(
                    get: { model.editFailure != nil && model.proposal == nil && model.editing == nil },
                    set: { if !$0 { model.editFailure = nil } }
                )
            ) {}
    }
}

public extension View {
    func personSheets(
        _ model: PeopleModel, thumbnail: @escaping PeopleThumbnail, picker: PickPersonContact? = nil
    ) -> some View {
        modifier(PersonSheets(model: model, thumbnail: thumbnail, picker: picker))
    }
}
