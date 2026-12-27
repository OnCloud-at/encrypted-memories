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
    private var mergeCandidates: PeopleRead<[FacePerson]>?
    @ObservationIgnored private var request = 0
    @ObservationIgnored private weak var search: MLSmartSearchController?

    public var directory: PeopleDirectory? { directoryRead?.revision.valid == true ? directoryRead : nil }
    public var selected: FacePerson? { detailRead?.current?.person }
    public var title: String { selected?.details.name ?? L10n.string("people.add_name") }
    public private(set) var failed = false
    public private(set) var shouldCloseDetail = false
    public private(set) var isSaving = false
    public private(set) var mergeProgress: Progress?
    public var editFailure: FaceStoreError?
    public var notice: UndoNoticeContent?
    public var editing: FacePerson?
    public var editingFace: FaceInPhoto?
    var editingAvailable = true
    var merging: FacePerson?
    private var shownProposal: (value: PersonMergeProposal, revision: MLNameRevision)?
    var proposal: PersonMergeProposal? { shownProposal?.revision.valid == true ? shownProposal?.value : nil }

    func cancelMergeChoice() { shownProposal = nil }
    var mergeDraft: PersonMergeDraft?
    var candidates: [FacePerson] { mergeCandidates?.current ?? [] }

    public init() {}

    public func collection(for id: Int64) -> ShownSmartCollection {
        let current = detailID?.rawValue == id ? detailRead?.current : nil
        let content: SmartCollectionContent =
            current.map { .photos($0.photos, isComplete: true) } ?? (failed ? .failed : .loading)
        return ShownSmartCollection(route: .person(id), content: content)
    }

    public func follow(_ search: MLSmartSearchController?, person id: Int64? = nil) async {
        let person = id.map(FacePersonID.init(rawValue:))
        request &+= 1
        if detailID != person || self.search !== search {
            detailID = person
            detailRead = nil
            shouldCloseDetail = false
        }
        bind(search)
        guard let search, let changes = await search.lifecycleActor.peopleChanges() else {
            failed = search != nil
            return
        }
        for await _ in changes {
            guard isCurrent(search), !Task.isCancelled, detailID == person else { return }
            await refresh()
            // The version on every result can revoke it while ordinary progress is coalesced.
            try? await Task.sleep(for: SmartCollectionModel.refreshInterval)
        }
    }

    func bind(_ search: MLSmartSearchController?) {
        guard self.search !== search else { return }
        request &+= 1
        self.search = search
        directoryRead = nil
        detailRead = nil
        failed = false
        notice = nil
        mergeProgress = nil
        editing = nil
        editingFace = nil
        merging = nil
        cancelMergeChoice()
        mergeDraft = nil
        mergeCandidates = nil
        editFailure = nil
    }

    func isCurrent(_ search: MLSmartSearchController) -> Bool {
        self.search === search && Self.sourceID(search) != nil
    }

    public static func sourceID(_ search: MLSmartSearchController?) -> ObjectIdentifier? {
        guard let search, search.snapshot.isEnabled, search.snapshot.removal == .none else { return nil }
        return ObjectIdentifier(search)
    }

    func refresh() async {
        guard let search, isCurrent(search) else { return }
        request &+= 1
        let current = request
        let lifecycle = search.lifecycleActor
        do {
            if let detailID {
                let read = try await lifecycle.personDetail(detailID)
                guard current == request, !Task.isCancelled, isCurrent(search), let detail = read.current else {
                    return
                }
                detailRead = read
                shouldCloseDetail = detail.person == nil || detail.photos.isEmpty
            }
            if detailID == nil || editing != nil || directory == nil {
                let overview = try await lifecycle.peopleDirectory()
                guard current == request, !Task.isCancelled, isCurrent(search), overview.revision.valid else { return }
                directoryRead = overview
            }
            failed = false
            if let person = editing {
                let read = try await lifecycle.personDetail(person.id)
                guard current == request, isCurrent(search), !Task.isCancelled, editing?.id == person.id else { return }
                if let fresh = read.current?.person {
                    editingAvailable = editingFace.map(fresh.contains) != false
                } else {
                    editingAvailable = false
                }
                if editingAvailable { editing = read.current?.person }
            }
            if let person = merging, mergeCandidates?.current == nil {
                let currentPerson = try await lifecycle.personDetail(person.id).current?.person
                let read: PeopleRead<[FacePerson]>?
                if let currentPerson {
                    read = try await lifecycle.mergeCandidates(for: currentPerson)
                } else {
                    read = nil
                }
                guard current == request, isCurrent(search), !Task.isCancelled, merging?.id == person.id else { return }
                if read?.current?.isEmpty == false {
                    merging = currentPerson
                    mergeCandidates = read
                } else {
                    merging = nil
                }
            }
        } catch {
            guard current == request, !Task.isCancelled, isCurrent(search) else { return }
            if error as? FaceStoreError != .changed {
                directoryRead = nil
                detailRead = nil
                failed = true
            }
        }
    }

    func openEditor(_ person: FacePerson) {
        editingFace = nil
        editingAvailable = true
        editing = person
    }

    func openEditor(for face: FaceInPhoto) async {
        guard let search, isCurrent(search) else { return }
        do {
            let person = try await search.lifecycleActor.personDetail(face.person)
            guard isCurrent(search), !Task.isCancelled, let match = person.current?.person, match.contains(face) else {
                throw FaceStoreError.changed
            }
            editing = match
            editingFace = face
            editingAvailable = true
            await refresh()
        } catch {
            if isCurrent(search) { editFailure = .changed }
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
        do {
            let read = try await search.lifecycleActor.personDetail(face.person)
            guard isCurrent(search), !Task.isCancelled, let person = read.current?.person else {
                throw FaceStoreError.changed
            }
            await save(.separateFace(person, face), feedback: separationMessage(face.details))
        } catch {
            if isCurrent(search) { editFailure = .changed }
        }
    }

    private func separationMessage(_ details: FacePersonDetails) -> String {
        details.name.map { L10n.string("people.removed \($0)") } ?? L10n.string("people.separated")
    }

    func canChooseMerge(for person: FacePerson) -> Bool {
        (directory?.mergeCandidateCount ?? 0) > (person.photoCount > 0 ? 1 : 0)
    }

    func chooseMerge(for person: FacePerson, draft: PersonMergeDraft? = nil) async {
        guard let search, isCurrent(search) else { return }
        do {
            let results = try await search.lifecycleActor.mergeCandidates(for: person)
            guard isCurrent(search), !Task.isCancelled, results.current?.isEmpty == false else { return }
            mergeCandidates = results
            mergeDraft = draft
            merging = person
        } catch {
            if isCurrent(search) { editFailure = .unavailable }
        }
    }

    @discardableResult
    func save(_ edit: PersonEdit, feedback: String? = nil) async -> Bool {
        guard !isSaving, let search, isCurrent(search) else { return false }
        isSaving = true
        let result: PersonCorrection?
        do {
            result = try await search.lifecycleActor.editPerson(edit)
        } catch {
            isSaving = false
            if isCurrent(search) {
                editFailure = error as? FaceStoreError ?? .unavailable
                await refresh()
            }
            return false
        }
        isSaving = false
        guard isCurrent(search) else { return false }

        if let result, result.canUndo, let feedback {
            notice = UndoNoticeContent(
                message: feedback, systemImage: "person.crop.circle", consumesOnTap: false,
                canUndo: { [weak self] in
                    result.canUndo && self?.isSaving == false && Self.sourceID(self?.search) != nil
                },
                undo: { [weak self] in
                    Task {
                        guard let self, self.notice != nil else { return }
                        await self.save(.undo(result))
                    }
                })
        }
        if result?.canUndo == true && feedback == nil { notice = nil }
        if case .undo = edit {
            notice = nil
        } else {
            editing = nil
            editingFace = nil
            merging = nil
            cancelMergeChoice()
        }
        await refresh()
        return true
    }

    func changeVisibility(_ person: FacePerson, face: FaceInPhoto? = nil) async {
        await save(
            .hide(person, !person.isHidden, face: face),
            feedback: person.isHidden ? L10n.string("people.unhidden") : L10n.string("people.did_hide"))
    }

    func prepareMerge(_ people: [FacePerson], draft: PersonMergeDraft? = nil) {
        guard people.count > 1 else { return }
        do {
            let proposal = try PersonMergeProposal(people, draft: draft)
            if proposal.needsChoice {
                guard let revision = directory?.revision ?? detailRead?.revision, revision.valid else {
                    throw FaceStoreError.changed
                }
                shownProposal = (proposal, revision)
            } else {
                Task { await merge(proposal, choices: nil) }
            }
        } catch {
            editFailure = .changed
        }
    }

    func merge(_ proposal: PersonMergeProposal, choices: FacePersonDetails?) async {
        let people = proposal.participants
        guard !isSaving, let winner = people.max(by: { $0.photoCount < $1.photoCount }) else { return }
        let progress = Progress(totalUnitCount: -1)
        mergeProgress = progress
        defer { mergeProgress = nil }
        if !(await save(
            .merge(people, winner: winner.id, choices: choices, progress: progress, draft: proposal.draft),
            feedback: L10n.string("people.merged")))
        {
            // Require a fresh pick after the participants changed. The form draft remains open.
            cancelMergeChoice()
            merging = nil
        }
    }
}
