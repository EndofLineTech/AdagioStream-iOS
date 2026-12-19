import XCTest
@testable import AdagioStream

/// beads_mobilemusic-1vw: offsets from the visible (deduped) Favorites list
/// must be applied to the persisted `favoriteOrder`, which can also hold IDs
/// that aren't currently visible (unloaded provider, deduped duplicates).
final class FavoriteReorderTests: XCTestCase {

    func testMovesWhenEverythingIsVisible() {
        let result = ProviderManager.reorderedFavoriteOrder(
            ["a", "b", "c"], groups: [["a"], ["b"], ["c"]],
            from: IndexSet(integer: 2), to: 0
        )
        XCTAssertEqual(result, ["c", "a", "b"])
    }

    func testHiddenIDsKeepTheirSlots() {
        // "x" isn't visible; the user drags "c" (visible index 2) to the top.
        let result = ProviderManager.reorderedFavoriteOrder(
            ["a", "x", "b", "c"], groups: [["a"], ["b"], ["c"]],
            from: IndexSet(integer: 2), to: 0
        )
        XCTAssertEqual(result, ["c", "x", "a", "b"])
    }

    func testMoveDownUsesSwiftUIDestinationSemantics() {
        // SwiftUI onMove: dragging index 0 below the last row gives destination == count.
        let result = ProviderManager.reorderedFavoriteOrder(
            ["a", "b", "x", "c"], groups: [["a"], ["b"], ["c"]],
            from: IndexSet(integer: 0), to: 3
        )
        XCTAssertEqual(result, ["b", "c", "x", "a"])
    }

    /// A custom-playlist favorite `p` precedes an account channel `r` with the
    /// same stream URL: the list shows [r, q] (r in p's slot).
    func testDuplicateURLPairReordersInsteadOfNoOp() {
        let order = ["p", "q", "r"]
        let groups = [["p", "r"], ["q"]]
        let result = ProviderManager.reorderedFavoriteOrder(
            order, groups: groups, from: IndexSet(integer: 1), to: 0
        )
        XCTAssertEqual(result, ["q", "p", "r"])
        XCTAssertNotEqual(result, order)
    }

    func testNoOpDragLeavesOrderUnchanged() {
        let order = ["a", "x", "b"]
        let result = ProviderManager.reorderedFavoriteOrder(
            order, groups: [["a"], ["b"]], from: IndexSet(integer: 0), to: 1
        )
        XCTAssertEqual(result, order)
    }
}
