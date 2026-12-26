import DesignSystemCore
import Foundation
import MLSearchCore
import Observation
import PhotosCore

/// One window's People presentation. The lifecycle owns every read and edit.
@Observable
@MainActor
public final class PeopleModel {
    public private(set) var directory: PeopleDirectory?
    public private(set) var failed = false
    public private(set) var selected: FacePerson?
    public private(set) var photos: SmartCollectionContent = .loading
    public private(set) var shouldCloseDetail = false
    private var detailID: FacePersonID?
    public var title: String { selected?.details.name ?? L10n.string("people.add_name") }

    public var removeTitle: String {
        selected?.details.name.map { L10n.string("people.remove_named \($0)") } ?? L10n.string("people.remove")
    }

    public func collection(for id: Int64) -> ShownSmartCollection {
        ShownSmartCollection(route: .person(id), content: detailID?.rawValue == id ? photos : .loading)
    }

    public private(set) var isSaving = false
    public private(set) var mergeProgress: Progress?
    public var editFailure: FaceStoreError?
    public var notice: UndoNoticeContent?
    public var editing: FacePerson?
    public var participants: [FacePerson] = []
    public var merging: FacePerson?
    public private(set) var candidates: [FacePerson] = []
    @ObservationIgnored private var request = 0
    @ObservationIgnored private weak var search: MLSmartSearchController?

    public init() {}

    public func follow(_ search: MLSmartSearchController?, person id: Int64? = nil) async {
        let person = id.map(FacePersonID.init(rawValue:))
        let enabled = search?.snapshot.isEnabled == true
        request &+= 1
        if !enabled || detailID != person || self.search !== search {
            detailID = person
            selected = nil
            shouldCloseDetail = false
            photos = .loading
        }
        bind(enabled ? search : nil)
        guard let search, search.snapshot.isEnabled else { return }
        let changes = await search.lifecycleActor.peopleChanges()
        guard !Task.isCancelled, self.search === search, detailID == person else { return }
        guard let changes else {
            failed = true
            photos = .failed
            return
        }
        for await _ in changes {
            guard !Task.isCancelled, self.search === search else { return }
            await refresh()
            // Indexing can report after each photo. Only a visible page follows it.
            try? await Task.sleep(for: SmartCollectionModel.refreshInterval)
        }
    }

    func bind(_ search: MLSmartSearchController?) {
        if self.search !== search {
            request &+= 1
            failed = false
            directory = nil
            notice = nil
            mergeProgress = nil
            editing = nil
            merging = nil
            participants = []
            candidates = []
            editFailure = nil
            self.search = search
        }
    }

    public func refresh() async {
        guard let search, search.snapshot.isEnabled else { return }
        request &+= 1
        let current = request
        do {
            let lifecycle = search.lifecycleActor
            if let detailID {
                if directory == nil {
                    let overview = try await lifecycle.peopleDirectory()
                    guard current == request, !Task.isCancelled, search.snapshot.isEnabled else { return }
                    directory = overview
                }
                let person = try await lifecycle.person(detailID)
                let ids: Set<PhotoUID> = person == nil ? [] : try await lifecycle.personPhotos(detailID)
                guard current == request, !Task.isCancelled, search.snapshot.isEnabled else { return }
                selected = person
                shouldCloseDetail = person == nil || ids.isEmpty
                photos = .photos(ids, isComplete: true)
            } else {
                let result = try await lifecycle.peopleDirectory()
                guard current == request, !Task.isCancelled, search.snapshot.isEnabled else { return }
                directory = result
            }
            failed = false
        } catch {
            guard current == request, !Task.isCancelled else { return }
            selected = nil
            directory = nil
            failed = true
            photos = .failed
        }
    }

    @discardableResult
    public func setCover(_ uid: PhotoUID) async -> Bool {
        guard let search, let selected else { return false }
        do {
            let faces = try await search.lifecycleActor.people(in: uid)
            guard self.search === search, let face = faces.first(where: { $0.person == selected.id }) else {
                throw FaceStoreError.changed
            }
            guard self.selected?.id == selected.id else { return false }
            return await save(.update(selected, [.cover(face.face.id)]))
        } catch {
            if self.search === search { editFailure = .changed }
            return false
        }
    }

    public func separate(_ selection: Set<PhotoUID>) async -> Bool {
        guard let selected else { return false }
        return await separate(selection, from: selected)
    }

    @discardableResult
    func separate(_ selection: Set<PhotoUID>, from selected: FacePerson) async -> Bool {
        guard !selection.isEmpty else { return false }
        let message =
            selected.details.name.map { L10n.string("people.removed \($0)") } ?? L10n.string("people.separated")
        return await save(.separate(selected, selection), feedback: message)
    }

    public func chooseMerge(for person: FacePerson) async {
        guard let search else { return }
        do {
            let results = try await search.lifecycleActor.mergeCandidates(for: person)
            guard self.search === search, search.snapshot.isEnabled, !Task.isCancelled else { return }
            candidates = results
            merging = person
        } catch {
            if self.search === search { editFailure = .unavailable }
        }
    }

    @discardableResult
    public func save(_ edit: PersonEdit, feedback: String? = nil) async -> Bool {
        guard !isSaving, let search, search.snapshot.isEnabled else { return false }
        isSaving = true
        defer { isSaving = false }
        do {
            let correction = try await search.lifecycleActor.editPerson(edit)
            guard self.search === search, search.snapshot.isEnabled else { return false }
            notice = nil
            if let correction, let feedback {
                notice = UndoNoticeContent(message: feedback, systemImage: "person.crop.circle") { [weak self] in
                    Task { await self?.save(.undo(correction)) }
                }
            }
            editing = nil
            merging = nil
            await refresh()
            return true
        } catch {
            if self.search === search { editFailure = error as? FaceStoreError ?? .unavailable }
            return false
        }
    }
}

extension PeopleModel {
    public func changeVisibility(_ person: FacePerson) async {
        await save(
            .hide(person, !person.isHidden),
            feedback: person.isHidden ? L10n.string("people.unhidden") : L10n.string("people.did_hide"))
    }

    public func prepareMerge(_ people: [FacePerson]) {
        guard people.count > 1 else { return }
        merging = nil
        editing = nil
        let details = people.map(\.details)
        func conflicts<T: Hashable>(_ key: KeyPath<FacePersonDetails, T?>) -> Bool {
            Set(details.compactMap { $0[keyPath: key] }).count > 1
        }
        if conflicts(\.name) || conflicts(\.birthDate) || conflicts(\.contactIdentifier) || conflicts(\.coverID) {
            participants = people
        } else {
            Task { await merge(people, choices: nil) }
        }
    }

    public func merge(_ people: [FacePerson], choices: FacePersonDetails?) async {
        guard !isSaving, let winner = people.max(by: { $0.photoCount < $1.photoCount }) else { return }
        let progress = Progress(totalUnitCount: -1)
        mergeProgress = progress
        defer { mergeProgress = nil }
        if await save(
            .merge(people, winner: winner.id, choices: choices, progress: progress),
            feedback: L10n.string("people.merged"))
        {
            participants = []
        }
    }
}
