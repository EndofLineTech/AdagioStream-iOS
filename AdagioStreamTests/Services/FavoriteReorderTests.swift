import XCTest
@testable import AdagioStream

/// beads_mobilemusic-1vw: offsets from the visible (deduped) Favorites list
/// must be applied to the persisted `favoriteOrder`, which can also hold IDs
/// that aren't currently visible (unloaded provider, deduped duplicates).
final class FavoriteReorderTests: XCTestCase {

    func testMovesWhenEverythingIsVisible() {
        let result = ProviderManager.reorderedFavoriteOrder(
            ["a", "b", "c"], visibleIDs: ["a", "b", "c"],
            from: IndexSet(integer: 2), to: 0
        )
        XCTAssertEqual(result, ["c", "a", "b"])
    }

    func testHiddenIDsKeepTheirSlots() {
        // "x" isn't visible; the user drags "c" (visible index 2) to the top.
        let result = ProviderManager.reorderedFavoriteOrder(
            ["a", "x", "b", "c"], visibleIDs: ["a", "b", "c"],
            from: IndexSet(integer: 2), to: 0
        )
        XCTAssertEqual(result, ["c", "x", "a", "b"])
    }

    func testMoveDownUsesSwiftUIDestinationSemantics() {
        // SwiftUI onMove: dragging index 0 below the last row gives destination == count.
        let result = ProviderManager.reorderedFavoriteOrder(
            ["a", "b", "x", "c"], visibleIDs: ["a", "b", "c"],
            from: IndexSet(integer: 0), to: 3
        )
        XCTAssertEqual(result, ["b", "c", "x", "a"])
    }
}
