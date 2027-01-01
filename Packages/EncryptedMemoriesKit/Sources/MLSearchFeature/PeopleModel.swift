import DesignSystemCore
import Foundation
import MLSearchCore
import Observation
import PhotosCore

/// One window's People presentation. Reads carry the lifecycle revision and edits carry the shown records.
@Observable
@MainActor
public final class PeopleModel {
    private var directoryRead: PeopleDirectory?
    private var detailRead: PeopleRead<PersonPhotos>?
    private var detailID: FacePersonID?
    private var followsOverview = false
    private var formID = UUID()
    private var pickerRequest: (id: UUID, person: FacePersonID)?
    private var refusedForm: UUID?
    @ObservationIgnored private var request = 0
    @ObservationIgnored private weak var search: MLSmartSearchController?
    private(set) var session: UUID?

    public var directory: PeopleDirectory? { directoryRead }
    public var selected: FacePerson? { detailRead?.presented?.person }
    public var title: String { selected?.details.name ?? L10n.string("people.add_name") }
    public private(set) var failed = false
    public var shouldCloseDetail: Bool {
        guard let detailRead else { return detailID != nil && session == nil }
        return detailRead.presented?.person == nil
    }
    public private(set) var isSaving = false
    public private(set) var mergeProgress: Progress?
    public var editFailure: FaceStoreError?
    public var notice: UndoNoticeContent?
    private(set) var editing: FacePerson?
    private(set) var editingFace: FaceInPhoto?
    private(set) var editingAvailable = true
    private(set) var merging: FacePerson?
    private(set) var proposal: PersonMergeProposal?
    private(set) var mergeDraft: PersonMergeDraft?
    private var offeredCandidates: [FacePerson] = []
    var candidates: [FacePerson] { offeredCandidates.filter { admitsMerge($0.id) } }
    var locksDraft: Bool { isSaving || pickerRequest != nil || merging != nil || proposal != nil }
    var mergeWithdrawn: Bool {
        if let proposal { return proposal.participants.contains { !admitsMerge($0.id) } }
        return (pickerRequest?.person ?? merging?.id).map { !admitsMerge($0) } ?? false
    }

    func admitsMerge(_ id: FacePersonID) -> Bool { directory?.admitsMerge(id) != false }

    func cancelMergeChoice() { proposal = nil }

    func closeMergePicker() {
        pickerRequest = nil
        merging = nil
        mergeDraft = nil
        offeredCandidates = []
        cancelMergeChoice()
    }

    func closeEditor() {
        formID = UUID()
        refusedForm = nil
        editing = nil
        editingFace = nil
        closeMergePicker()
    }

    public init() {}

    public func collection(for id: Int64) -> ShownSmartCollection {
        let current = detailID?.rawValue == id ? detailRead?.presented : nil
        let content: SmartCollectionContent =
            current.map { .photos($0.photos, isComplete: true) } ?? (failed ? .failed : .loading)
        return ShownSmartCollection(route: .person(id), content: content)
    }

    public func follow(_ search: MLSmartSearchController?, person id: Int64? = nil) async {
        guard !Task.isCancelled else { return }
        let person = id.map(FacePersonID.init(rawValue:))
        request &+= 1
        if detailID != person || self.search !== search {
            detailID = person
            detailRead = nil
        }
        bind(search)
        followsOverview = search != nil && person == nil
        guard let search, let changes = await search.lifecycleActor.peopleChanges() else {
            failed = search != nil
            return
        }
        for await _ in changes {
            guard isCurrent(search), !Task.isCancelled, detailID == person else { return }
            await refresh()
        }
    }

    func bind(_ search: MLSmartSearchController?) {
        let source = Self.sourceID(search)
        guard self.search !== search || session != source else { return }
        request &+= 1
        self.search = search
        session = source
        directoryRead = nil
        detailRead = nil
        failed = false
        notice = nil
        mergeProgress = nil
        closeEditor()
        editFailure = nil
    }

    func isCurrent(_ search: MLSmartSearchController) -> Bool {
        self.search === search && session != nil && Self.sourceID(search) == session
    }

    public static func sourceID(_ search: MLSmartSearchController?) -> UUID? {
        guard let search, search.allowsPeople else { return nil }
        return search.snapshot.peopleSession
    }

    func refresh() async {
        guard let search, isCurrent(search) else { return }
        request &+= 1
        let current = request
        let lifecycle = search.lifecycleActor
        do {
            if let detailID {
                let read = try await lifecycle.personDetail(detailID)
                guard current == request, !Task.isCancelled, isCurrent(search),
                    read.isAuthoritative, read.current != nil
                else {
                    return
                }
                detailRead = read
            }
            if let face = editingFace {
                let available = try await lifecycle.containsPeopleAnchor(face)
                guard current == request, isCurrent(search), !Task.isCancelled, editingFace == face else { return }
                editingAvailable = available
                if !available { closeMergePicker() }
            }
            if followsOverview || editing != nil {
                let overview = try await lifecycle.peopleDirectory(retaining: directoryRead)
                guard current == request, !Task.isCancelled, isCurrent(search), overview.revision.valid else { return }
                present(overview)
            }
            failed = false
        } catch {
            guard current == request, !Task.isCancelled, isCurrent(search) else { return }
            if error as? FaceStoreError != .changed {
                failed = true
            }
        }
    }

    func present(_ overview: PeopleDirectory) {
        if overview.isAuthoritative || directoryRead == nil {
            directoryRead = overview
        } else {
            directoryRead?.suspendProgress()
        }
    }

    func openEditor(_ person: FacePerson) {
        closeEditor()
        editingAvailable = true
        editing = person
    }

    func openEditor(for face: FaceInPhoto) async {
        guard let search, isCurrent(search) else { return }
        closeEditor()
        let opening = formID
        do {
            let person = try await search.lifecycleActor.personDetail(face.person)
            guard isCurrent(search), !Task.isCancelled, formID == opening else { return }
            guard let match = person.current?.person, match.contains(face), match.details == face.details else {
                throw FaceStoreError.changed
            }
            editing = match
            editingFace = face
            editingAvailable = true
        } catch {
            if isCurrent(search), formID == opening { editFailure = .changed }
        }
    }

    func refreshEditorAfterRefusal() async {
        guard let person = editing, let search, isCurrent(search), refusedForm == formID else { return }
        refusedForm = nil
        let expectedForm = formID
        let read = try? await search.lifecycleActor.personDetail(person.id)
        guard isCurrent(search), formID == expectedForm, !Task.isCancelled,
            let read, read.isAuthoritative, let current = read.current
        else { return }
        if let fresh = current.person, editingFace.map(fresh.contains) != false {
            editing = fresh
        }
    }

    func setCover(_ face: FaceID, expected: FacePerson) async -> Bool {
        guard selected?.id == expected.id else { return false }
        return await save(.update(expected, [.cover(face)]))
    }

    func separate(_ selection: Set<PhotoUID>, from person: FacePerson) async -> Bool {
        guard !selection.isEmpty else { return false }
        return await save(.separate(person, selection), feedback: separationMessage(person.details))
    }

    func separate(_ face: FaceInPhoto) async {
        guard let search, isCurrent(search) else { return }
        let source = session
        do {
            let read = try await search.lifecycleActor.personDetail(face.person)
            guard source == session, isCurrent(search), !Task.isCancelled, let person = read.current?.person else {
                throw FaceStoreError.changed
            }
            await save(.separateFace(person, face), feedback: separationMessage(face.details))
        } catch {
            if source == session, isCurrent(search) { editFailure = .changed }
        }
    }

    private func separationMessage(_ details: FacePersonDetails) -> String {
        details.name.map { L10n.string("people.removed \($0)") } ?? L10n.string("people.separated")
    }

    func canChooseMerge(for person: FacePerson) -> Bool {
        (directory?.mergeCandidateCount ?? 0) > (person.photoCount > 0 ? 1 : 0)
    }

    func chooseMerge(for person: FacePerson, draft: PersonMergeDraft? = nil) async {
        guard !locksDraft, let search, isCurrent(search), admitsMerge(person.id), draft == nil || editingAvailable
        else { return }
        closeMergePicker()
        let picking = UUID()
        pickerRequest = (picking, person.id)
        defer { if pickerRequest?.id == picking { pickerRequest = nil } }
        do {
            let results = try await search.lifecycleActor.mergeCandidates(for: person)
            guard isCurrent(search), !Task.isCancelled, pickerRequest?.id == picking, !mergeWithdrawn,
                let offered = results.current, !offered.isEmpty
            else { return }
            offeredCandidates = offered
            mergeDraft = draft
            merging = person
        } catch {
            if isCurrent(search), pickerRequest?.id == picking { editFailure = .unavailable }
        }
    }

    @discardableResult
    func save(_ edit: PersonEdit, feedback: String? = nil) async -> Bool {
        guard !isSaving, let search, isCurrent(search), let source = session else { return false }
        let expectedForm = formID
        isSaving = true
        let result: PersonCorrection?
        do {
            result = try await search.lifecycleActor.editPerson(edit, session: source)
        } catch {
            isSaving = false
            if isCurrent(search), formID == expectedForm {
                let reason = error as? FaceStoreError ?? .unavailable
                if editing != nil && (reason == .changed || reason == .invalidFace) { refusedForm = formID }
                editFailure = reason
                await refresh()
            }
            return false
        }
        isSaving = false
        guard source == session, isCurrent(search) else { return false }

        if let result, result.canUndo, let feedback {
            notice = UndoNoticeContent(
                message: feedback, systemImage: "person.crop.circle", consumesOnTap: false,
                canUndo: { [weak self] in
                    result.canUndo && self?.isSaving == false && Self.sourceID(self?.search) == source
                },
                undo: { [weak self] in
                    Task {
                        guard let self, self.session == source, self.notice != nil else { return }
                        await self.save(.undo(result))
                    }
                })
        }
        if result?.canUndo == true && feedback == nil { notice = nil }
        if case .undo = edit {
            notice = nil
        } else if formID == expectedForm {
            closeEditor()
        }
        await refresh()
        return true
    }

    func changeVisibility(_ person: FacePerson, face: FaceInPhoto? = nil) async {
        await save(
            .hide(person, !person.isHidden, face: face),
            feedback: person.isHidden ? L10n.string("people.unhidden") : L10n.string("people.did_hide"))
    }

    func prepareMerge(_ people: [FacePerson], draft: PersonMergeDraft? = nil) async {
        guard !isSaving, pickerRequest == nil, people.count > 1,
            people.allSatisfy({ admitsMerge($0.id) }), draft == nil || editingAvailable
        else { return }
        do {
            let proposal = try PersonMergeProposal(people, draft: draft)
            if proposal.needsChoice {
                self.proposal = proposal
            } else {
                await merge(proposal, choices: nil)
            }
        } catch {
            editFailure = .changed
        }
    }

    func merge(_ proposal: PersonMergeProposal, choices: FacePersonDetails?) async {
        let people = proposal.participants
        guard !isSaving, people.allSatisfy({ admitsMerge($0.id) }), proposal.draft == nil || editingAvailable,
            let winner = PersonMergeProposal.winner(in: people)
        else { return }
        let progress = Progress(totalUnitCount: -1)
        mergeProgress = progress
        defer { mergeProgress = nil }
        if !(await save(
            .merge(people, winner: winner, choices: choices, progress: progress, draft: proposal.draft),
            feedback: L10n.string("people.merged")))
        {
            // Require a fresh pick after the participants changed. The form draft remains open.
            closeMergePicker()
        }
    }
}
