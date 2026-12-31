import DesignSystemCore
import Foundation
import MLSearchCore
import PhotosCore
import SwiftUI

public typealias PickPersonContact = @MainActor (Binding<Bool>, @escaping (FaceContact) -> Void) -> AnyView

private struct PersonForm: View {
    let person: FacePerson
    @Bindable var model: PeopleModel
    let thumbnail: PeopleThumbnail
    let picker: PickPersonContact
    @Environment(\.dismiss) private var dismiss
    @State private var draft: FacePersonDetails
    @State private var showPicker = false

    init(
        person: FacePerson, model: PeopleModel, thumbnail: @escaping PeopleThumbnail,
        picker: @escaping PickPersonContact
    ) {
        self.person = person
        self.model = model
        self.thumbnail = thumbnail
        self.picker = picker
        _draft = State(initialValue: person.details)
    }

    private var name: String? { draft.nameForSave(previousContact: person.details.contact) }

    private var fields: [PersonField] {
        var result: [PersonField] = []
        if name != person.details.name { result.append(.name(name)) }
        if draft.birthDate != person.details.birthDate { result.append(.birthday(draft.birthDate)) }
        if draft.contact != person.details.contact { result.append(.contact(draft.contact)) }
        return result
    }

    private var mergeDraft: PersonMergeDraft {
        PersonMergeDraft(person: person.id, fields: fields, face: model.editingFace)
    }

    private var suggestions: [FacePerson] {
        let term = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !term.isEmpty else { return [] }
        return Array(
            (model.directory?.named ?? []).lazy.filter {
                $0.id != person.id && model.admitsMerge($0.id)
                    && $0.details.name?.localizedStandardContains(term) == true
            }.prefix(PeopleSearchToken.suggestionLimit))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(
                        L10n.string("albums.name_label"),
                        text: Binding(get: { name ?? "" }, set: { draft.name = $0 })
                    )
                    .accessibilityIdentifier("people.name")
                    ForEach(suggestions, id: \.id) { other in
                        Button {
                            Task { await model.prepareMerge([person, other], draft: mergeDraft) }
                        } label: {
                            HStack {
                                PeoplePortrait(face: other.cover, name: other.details.name, thumbnail: thumbnail)
                                    .frame(width: 48, height: 48)
                                Label(other.details.name ?? "", systemImage: "person.2.arrow.trianglehead.clockwise")
                            }
                        }.disabled(!model.editingAvailable)
                    }
                } footer: {
                    Text(L10n.string("people.name_footer"))
                }
                birthdayAndContact
                Section {
                    if model.canChooseMerge(for: person) {
                        Button(L10n.string("people.merge_with")) {
                            Task { await model.chooseMerge(for: person, draft: mergeDraft) }
                        }
                        .disabled(!model.editingAvailable)
                    }
                    Button(L10n.string("people.hide")) {
                        Task { await model.changeVisibility(person, face: model.editingFace) }
                    }
                    .disabled(!fields.isEmpty || !model.editingAvailable)
                }
                if !model.editingAvailable { Text(L10n.string("people.unavailable")) }
            }
            .disabled(model.locksDraft)
            .formStyle(.grouped)
            .navigationTitle(L10n.string(person.details.name == nil ? "people.add_name" : "people.rename"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("action.cancel")) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(model.isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.string("action.done")) {
                        Task { await model.save(.update(person, fields, face: model.editingFace)) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        fields.isEmpty || model.locksDraft || person.areDetailsUnreadable || !model.editingAvailable
                    )
                    .accessibilityIdentifier("people.save")
                }
            }
        }
        .task(id: person.id) { await model.refresh() }
        .interactiveDismissDisabled(model.isSaving)
        .onChange(of: person.details) { previous, current in
            if draft.name == previous.name { draft.name = current.name }
            if draft.birthDate == previous.birthDate { draft.birthDate = current.birthDate }
            if draft.contact == previous.contact { draft.contact = current.contact }
        }
        .modifier(PeopleMergeSheets(model: model, thumbnail: thumbnail, enabled: true))
    }

    private var birthdayAndContact: some View {
        Section {
            if draft.birthDate != nil {
                DatePicker(
                    L10n.string("people.birthday"), selection: birthday, in: ...Date.now, displayedComponents: .date)
                Button(L10n.string("people.remove_birthday")) { draft.birthDate = nil }
            } else {
                LabeledContent(L10n.string("people.birthday")) {
                    Button(draft.birthday?.title ?? L10n.string("albums.add_photos_confirm")) {
                        birthday.wrappedValue = draft.birthday?.dateForEditing ?? .now
                    }
                    .buttonStyle(.bordered)
                }
            }
            HStack {
                if let contact = draft.contact {
                    LabeledContent(L10n.string("people.contact"), value: contact.name)
                } else {
                    Button(L10n.string("people.contacts")) { showPicker = true }
                }
            }
            .background {
                picker($showPicker) { contact in
                    guard !model.locksDraft else { return }
                    draft.selectContact(contact)
                }
            }
            if draft.contact != nil {
                Button(L10n.string("people.unlink")) { draft.contact = nil }
            }
        } footer: {
            if draft.birthday == nil { Text(L10n.string("people.birthday_footer")) }
        }
    }

    private var birthday: Binding<Date> {
        let calendar = Calendar(identifier: .gregorian)
        return Binding {
            draft.birthDate?.dateForEditing ?? .now
        } set: { value in
            let components = calendar.dateComponents([.year, .month, .day], from: value)
            if let year = components.year, let month = components.month, let day = components.day {
                draft.birthDate = FaceBirthDate(year: year, month: month, day: day)
            }
        }
    }
}

private extension FaceBirthDate {
    var title: String {
        let calendar = Calendar(identifier: .gregorian)
        guard let date = calendar.date(from: DateComponents(year: year ?? 2000, month: month, day: day)) else {
            return ""
        }
        let style = Date.FormatStyle.dateTime.month(.wide).day()
        return date.formatted(year == nil ? style : style.year())
    }

    var dateForEditing: Date {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date.now
        if let year, let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) {
            return min(date, now)
        }
        return calendar.nextDate(
            after: now, matching: DateComponents(month: month, day: day), matchingPolicy: .strict,
            direction: .backward) ?? now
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
                        choice(\.birthDate, details, proposal.birthdayChoices, title: details.birthDate?.title ?? "")
                        let contactName = details.contact?.name ?? ""
                        choice(
                            \.contact, details, proposal.contactChoices,
                            title: contactName.isEmpty ? L10n.string("people.contact") : contactName)
                        choice(\.coverID, details, proposal.coverChoices, title: L10n.string("people.cover"))
                    }
                }
            }
            .disabled(model.isSaving)
            .formStyle(.grouped)
            .navigationTitle(L10n.string("people.choose_details"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("action.cancel")) { model.cancelMergeChoice() }
                        .disabled(model.isSaving)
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
            let selected = choices[keyPath: key] == value
            Button {
                choices[keyPath: key] = value
            } label: {
                Label(title, systemImage: selected ? "checkmark.circle.fill" : "circle")
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

private struct PeopleMergeSheets: ViewModifier {
    @Bindable var model: PeopleModel
    let thumbnail: PeopleThumbnail
    let enabled: Bool

    func body(content: Content) -> some View {
        content.sheet(
            isPresented: Binding(
                get: { enabled && !model.mergeWithdrawn && (model.merging != nil || model.proposal != nil) },
                set: { if !$0 && enabled { model.closeMergePicker() } })
        ) {
            Group {
                if let proposal = model.proposal {
                    MergeChoices(model: model, proposal: proposal, thumbnail: thumbnail)
                } else {
                    picker
                }
            }
            .safeAreaInset(edge: .bottom) { mergeProgress(model.mergeProgress) }
            .interactiveDismissDisabled(model.isSaving)
        }
        .onChange(of: model.mergeWithdrawn) { _, withdrawn in
            if withdrawn { model.closeMergePicker() }
        }
    }

    private var picker: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 88))], alignment: .leading, spacing: 16) {
                    ForEach(model.candidates, id: \.id) { other in
                        Button {
                            if let person = model.merging {
                                Task { await model.prepareMerge([person, other], draft: model.mergeDraft) }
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
                    Button(L10n.string("action.cancel")) { model.closeMergePicker() }
                        .disabled(model.isSaving)
                }
            }
        }
    }
}

@ViewBuilder private func mergeProgress(_ progress: Progress?) -> some View {
    if let progress, !progress.isFinished {
        ProgressView(progress).accessibilityLabel(L10n.string("duplicates.merge")).padding()
    }
}

private struct PersonSheets: ViewModifier {
    @Bindable var model: PeopleModel
    let thumbnail: PeopleThumbnail
    let picker: PickPersonContact
    @Environment(\.undoManager) private var undoManager

    private var failure: String {
        switch model.editFailure {
        case .incompatibleDetails: L10n.string("people.incompatible")
        default: L10n.string("people.failed")
        }
    }

    private func presented<T>(_ key: ReferenceWritableKeyPath<PeopleModel, T?>) -> Binding<Bool> {
        Binding(get: { model[keyPath: key] != nil }, set: { if !$0 { model[keyPath: key] = nil } })
    }

    private func registerUndo() {
        undoManager?.removeAllActions(withTarget: model)
        guard let notice = model.notice, notice.canUndo() else { return }
        undoManager?.registerUndo(withTarget: model) { target in
            MainActor.assumeIsolated {
                if target.notice == notice && notice.canUndo() { notice.undo() }
            }
        }
    }

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) { if model.proposal == nil { mergeProgress(model.mergeProgress) } }
            .overlay { UndoNoticeOverlay(notice: $model.notice) }
            .onChange(of: model.notice.flatMap { $0.canUndo() ? $0.id : nil }, initial: true) { _, _ in
                registerUndo()
            }
            .onChange(of: model.editFailure) { _, _ in registerUndo() }
            .onDisappear { undoManager?.removeAllActions(withTarget: model) }
            .sheet(
                isPresented: Binding(
                    get: { model.editing != nil }, set: { if !$0 { model.closeEditor() } })
            ) {
                if let person = model.editing {
                    PersonForm(person: person, model: model, thumbnail: thumbnail, picker: picker)
                        .alert(failure, isPresented: presented(\.editFailure)) {}
                        .onChange(of: model.editFailure) { old, current in
                            if old != nil && current == nil { Task { await model.refreshEditorAfterRefusal() } }
                        }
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
        _ model: PeopleModel, thumbnail: @escaping PeopleThumbnail, picker: @escaping PickPersonContact
    ) -> some View {
        modifier(PersonSheets(model: model, thumbnail: thumbnail, picker: picker))
    }
}
