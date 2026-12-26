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
    @State private var showPicker = false

    init(person: FacePerson, model: PeopleModel, thumbnail: @escaping PeopleThumbnail, picker: PickPersonContact?) {
        self.person = person
        self.model = model
        self.thumbnail = thumbnail
        self.picker = picker
        _draft = State(initialValue: person.details)
    }

    private var fields: [PersonField] {
        var result: [PersonField] = []
        if draft.name != person.details.name { result.append(.name(draft.name)) }
        if draft.birthDate != person.details.birthDate { result.append(.birthday(draft.birthDate)) }
        if draft.contactIdentifier != person.details.contactIdentifier {
            result.append(.contact(draft.contactIdentifier))
        }
        return result
    }

    private var suggestions: [FacePerson] {
        let term = draft.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !term.isEmpty else { return [] }
        return model.directory?.named.filter {
            $0.id != person.id && $0.details.name?.localizedStandardContains(term) == true
        } ?? []
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(
                        L10n.string("people.name"),
                        text: Binding(
                            get: { draft.name ?? "" }, set: { draft.name = $0 })
                    )
                    .accessibilityIdentifier("people.name")
                    ForEach(suggestions, id: \.id) { other in
                        Button {
                            model.prepareMerge([person, other])
                        } label: {
                            HStack {
                                PeoplePortrait(face: other.cover, name: other.details.name, thumbnail: thumbnail)
                                    .frame(width: 48, height: 48)
                                Text(other.details.name ?? "")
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
                        Button(L10n.string("people.add")) { birthday.wrappedValue = .now }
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
                    Button(L10n.string("people.merge_with")) {
                        model.editing = nil
                        Task { await model.chooseMerge(for: person) }
                    }
                    Button(L10n.string("people.hide")) { Task { await model.changeVisibility(person) } }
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
                        Task { await model.save(.update(person, fields)) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(fields.isEmpty || model.isSaving || person.areDetailsUnreadable)
                    .accessibilityIdentifier("people.save")
                }
            }
        }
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
    let thumbnail: PeopleThumbnail
    @State private var choices = FacePersonDetails()
    private var people: [FacePerson] { model.participants }

    private func distinct<T: Hashable>(_ key: KeyPath<FacePersonDetails, T?>) -> Set<T> {
        Set(people.compactMap { $0.details[keyPath: key] })
    }

    private var resolved: Bool {
        (distinct(\.name).count <= 1 || choices.name != nil)
            && (distinct(\.birthDate).count <= 1 || choices.birthDate != nil)
            && (distinct(\.contactIdentifier).count <= 1 || choices.contactIdentifier != nil)
            && (distinct(\.coverID).count <= 1 || choices.coverID != nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                ForEach(people, id: \.id) { person in
                    let details = person.details
                    Section {
                        PeoplePortrait(face: person.cover, name: details.name, thumbnail: thumbnail)
                            .frame(width: 72, height: 72)
                        choice(\.name, details, title: details.name ?? "")
                        if let birth = details.birthDate {
                            let date = Calendar(identifier: .gregorian).date(
                                from: DateComponents(year: birth.year, month: birth.month, day: birth.day))
                            choice(\.birthDate, details, title: date?.formatted(date: .long, time: .omitted) ?? "")
                        }
                        choice(\.contactIdentifier, details, title: L10n.string("people.contact"))
                        choice(\.coverID, details, title: L10n.string("people.cover"))
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(L10n.string("people.choose_details"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("action.cancel")) { model.participants = [] }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.string("people.merge")) { Task { await model.merge(people, choices: choices) } }
                        .disabled(!resolved || model.isSaving)
                }
            }
        }
    }

    @ViewBuilder private func choice<T: Hashable>(
        _ key: WritableKeyPath<FacePersonDetails, T?>, _ details: FacePersonDetails, title: String
    ) -> some View {
        if distinct(key).count > 1, let value = details[keyPath: key] {
            Button {
                choices[keyPath: key] = value
            } label: {
                Label(title, systemImage: choices[keyPath: key] == value ? "checkmark.circle.fill" : "circle")
            }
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
                .accessibilityLabel(L10n.string("people.merge"))
                .padding()
                .background(.regularMaterial)
        }
    }

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) { if model.participants.isEmpty { mergeProgress } }
            .overlay { UndoNoticeOverlay(notice: $model.notice) }
            .onChange(of: model.notice) { _, notice in
                undoManager?.removeAllActions(withTarget: model)
                if let notice {
                    undoManager?.registerUndo(withTarget: model) { target in
                        MainActor.assumeIsolated {
                            guard target.notice == notice else { return }
                            target.notice = nil
                            notice.undo()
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
            .sheet(isPresented: presented(\.merging)) {
                NavigationStack {
                    List(model.candidates, id: \.id) { other in
                        Button {
                            if let person = model.merging { model.prepareMerge([person, other]) }
                        } label: {
                            HStack {
                                PeoplePortrait(face: other.cover, name: other.details.name, thumbnail: thumbnail)
                                    .frame(width: 56, height: 56)
                                Text(other.details.name ?? L10n.string("people.unnamed"))
                            }
                        }
                    }
                    .navigationTitle(L10n.string("people.merge_with"))
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(L10n.string("action.cancel")) { model.merging = nil }
                        }
                    }
                }
            }
            .sheet(
                isPresented: Binding(get: { !model.participants.isEmpty }, set: { if !$0 { model.participants = [] } })
            ) {
                MergeChoices(model: model, thumbnail: thumbnail)
                    .interactiveDismissDisabled(model.isSaving)
                    .safeAreaInset(edge: .bottom) { mergeProgress }
                    .alert(failure, isPresented: presented(\.editFailure)) {}
            }
            .alert(
                failure,
                isPresented: Binding(
                    get: { model.editFailure != nil && model.participants.isEmpty && model.editing == nil },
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
