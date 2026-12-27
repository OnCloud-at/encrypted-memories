package enum GridSelectionCommand: Sendable, Equatable {
    case none
    case replace
    case toggle
    case range
}

/// Platform-neutral selection state for a flat grid order. Platform adapters decide how pointer, touch,
/// keyboard, or checkmark-mode input maps into `GridSelectionCommand`; this type only mutates selection.
package struct GridSelectionController<ID: Hashable & Sendable>: Equatable, Sendable {
    package private(set) var selected: Set<ID> = []
    private var anchorID: ID?

    private var marqueeBase: Set<ID> = []

    package init() {}

    package mutating func clear() -> Bool {
        guard !selected.isEmpty || anchorID != nil else { return false }
        selected.removeAll()
        anchorID = nil
        marqueeBase.removeAll()
        return true
    }

    package mutating func apply(
        _ command: GridSelectionCommand,
        flatIndex: Int,
        id: ID,
        orderedIDs: [ID]
    ) {
        switch command {
        case .replace:
            selected = [id]
            anchorID = id
        case .toggle:
            if selected.contains(id) {
                selected.remove(id)
            } else {
                selected.insert(id)
            }
            anchorID = id
        case .range:
            if let anchorID, let anchor = orderedIDs.firstIndex(of: anchorID), orderedIDs.indices.contains(flatIndex) {
                let lo = min(anchor, flatIndex)
                let hi = max(anchor, flatIndex)
                selected = Set(orderedIDs[lo...hi])
            } else {
                selected = [id]
                anchorID = id
            }
        case .none:
            break
        }
    }

    package mutating func reconcile(shown: (ID) -> Bool) -> Bool {
        let old = selected
        selected = GridProxy<ID>.actionIDs(selected, shown: shown)
        if let anchorID, !shown(anchorID) { self.anchorID = nil }
        marqueeBase = GridProxy<ID>.actionIDs(marqueeBase, shown: shown)
        return old != selected
    }

    package mutating func restore(_ ids: Set<ID>) {
        selected = ids
    }

    package mutating func marqueeBegan(additive: Bool) {
        marqueeBase = additive ? selected : []
    }

    package mutating func marqueeChanged(_ ids: Set<ID>) -> Bool {
        let newSelection = marqueeBase.union(ids)
        guard newSelection != selected else { return false }
        selected = newSelection
        return true
    }
}
