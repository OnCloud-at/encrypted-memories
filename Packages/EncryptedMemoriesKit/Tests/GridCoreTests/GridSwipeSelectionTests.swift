import CoreGraphics
import GridCore
import Testing

@Suite struct GridSwipeSelectionTests {
    private let ids = Array(0..<20)

    @Test func forwardRangeFillsWholeRowsInReadingOrder() throws {
        var range = try #require(GridSwipeSelection(anchorIndex: 2, orderedIDs: ids, selected: []))
        #expect(range.selects)
        #expect(range.selection == [2])
        let extended = range.extend(to: 9)
        #expect(extended)
        #expect(range.selection == Set(2...9))
        let repeated = range.extend(to: 9)
        #expect(!repeated)
    }

    @Test func backwardRangeSelectsFromFingerToAnchor() throws {
        var range = try #require(GridSwipeSelection(anchorIndex: 12, orderedIDs: ids, selected: [0]))
        range.extend(to: 5)
        #expect(range.selection == Set([0] + Array(5...12)))
        range.extend(to: 15)
        #expect(range.selection == Set([0] + Array(12...15)))
    }

    @Test func selectedAnchorDeselectsTheRange() throws {
        var range = try #require(GridSwipeSelection(anchorIndex: 4, orderedIDs: ids, selected: Set(0...10)))
        #expect(!range.selects)
        #expect(range.selection == Set(0...10).subtracting([4]))
        range.extend(to: 7)
        #expect(range.selection == Set([0, 1, 2, 3, 8, 9, 10]))
    }

    @Test func shrinkingRestoresEachPhotosPreviousState() throws {
        let before: Set = [3, 5, 14]
        var range = try #require(GridSwipeSelection(anchorIndex: 1, orderedIDs: ids, selected: before))
        range.extend(to: 16)
        #expect(range.selection == Set(1...16))
        range.extend(to: 4)
        #expect(range.selection == Set([1, 2, 3, 4, 5, 14]))
        range.extend(to: 1)
        #expect(range.selection == before.union([1]))

        var removal = try #require(GridSwipeSelection(anchorIndex: 5, orderedIDs: ids, selected: before))
        removal.extend(to: 14)
        #expect(removal.selection == [3])
        removal.extend(to: 5)
        #expect(removal.selection == [3, 14])
    }

    @Test func rangeEndClampsIntoTheItemOrder() throws {
        #expect(GridSwipeSelection(anchorIndex: 20, orderedIDs: ids, selected: []) == nil)
        var range = try #require(GridSwipeSelection(anchorIndex: 18, orderedIDs: ids, selected: []))
        range.extend(to: 99)
        #expect(range.currentIndex == 19)
        range.extend(to: -4)
        #expect(range.currentIndex == 0)
        #expect(range.selection == Set(0...18))
    }
    @MainActor
    @Test func aReloadRetainsSelectionAndRevocationBlocksActions() {
        let grid = GridProxy<Int>()
        var selection = GridSelectionController<Int>()
        selection.apply(.replace, flatIndex: 1, id: 2, orderedIDs: [1, 2, 3])
        grid.containsItem = nil
        #expect(grid.actionIDs(selection.selected, accepting: { _ in true }).isEmpty)
        #expect(selection.selected == [2])

        let reordered = [3, 1, 2, 4]
        grid.containsItem = { reordered.contains($0) }
        let reloadChangedSelection = selection.reconcile(shown: { reordered.contains($0) })
        #expect(!reloadChangedSelection)
        selection.apply(.range, flatIndex: 3, id: 4, orderedIDs: reordered)
        #expect(selection.selected == [2, 4])
        #expect(grid.actionIDs(selection.selected, accepting: { $0 == 4 }) == [4])

        let removedUnshownItems = selection.reconcile(shown: { $0 == 4 })
        #expect(removedUnshownItems)
        #expect(selection.selected == [4])
        let leftGrid = selection.clear()
        #expect(leftGrid)
        #expect(grid.actionIDs(selection.selected, accepting: { _ in true }).isEmpty)
    }
}
