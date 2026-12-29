// beads_mobilemusic-aqz.4: pure-math tests for PlaybackQueue (the type that
// owns the library queue's index/shuffle/repeat state). No VLC, no service.
// (PlaybackQueueTests is the older PlaybackSource-level suite.)

import XCTest
@testable import AdagioStream

final class PlaybackQueueNavigationTests: XCTestCase {

    private let api = NavidromeAPI(host: URL(string: "http://navidrome.example.com")!, username: "a", password: "b")
    private let count = 5
    /// Deterministic shuffle order used for every shuffle-on case.
    private let order = [2, 0, 4, 1, 3]

    /// Shuffle off, queue of `count` loaded and playing `index`.
    private func linear(_ repeatMode: RepeatMode, at index: Int) -> PlaybackQueue {
        var q = PlaybackQueue()
        q.repeatMode = repeatMode
        q.load(count: count, index: index, displayArtistName: "Artist", api: api)
        return q
    }

    /// Shuffle on with `order`, cursor at `position`.
    private func shuffled(_ repeatMode: RepeatMode, atPosition position: Int) -> PlaybackQueue {
        var q = PlaybackQueue()
        q.repeatMode = repeatMode
        q.shuffleEnabled = true
        q.load(count: count, index: order[position], displayArtistName: nil, api: api,
               shuffleOrder: order, shufflePosition: position)
        XCTAssertEqual(q.shuffleOrder, order, "precondition: saved order reused")
        return q
    }

    // MARK: - Shuffle off: next

    func testLinearNextMatrix() {
        // (repeat, from index, expected next; nil = stop)
        let cases: [(RepeatMode, Int, Int?)] = [
            (.off, 0, 1), (.off, 2, 3), (.off, 4, nil),
            (.one, 0, 1), (.one, 2, 3), (.one, 4, nil),   // .one doesn't trap manual next
            (.all, 0, 1), (.all, 2, 3), (.all, 4, 0),     // .all wraps
        ]
        for (mode, from, expected) in cases {
            var q = linear(mode, at: from)
            XCTAssertEqual(q.next(from: from, count: count), expected, "next \(mode) from \(from)")
            XCTAssertEqual(q.currentIndex, expected ?? from, "index after next \(mode) from \(from)")
        }
    }

    // MARK: - Shuffle off: previous

    func testLinearPreviousMatrix() {
        let cases: [(RepeatMode, Int, Int)] = [
            (.off, 0, 0), (.off, 2, 1), (.off, 4, 3),     // index 0 restarts current
            (.one, 0, 0), (.one, 2, 1), (.one, 4, 3),
            (.all, 0, 4), (.all, 2, 1), (.all, 4, 3),     // .all wraps to last
        ]
        for (mode, from, expected) in cases {
            var q = linear(mode, at: from)
            XCTAssertEqual(q.previous(from: from, count: count), expected, "previous \(mode) from \(from)")
            XCTAssertEqual(q.currentIndex, expected)
        }
    }

    // MARK: - Shuffle off: auto-advance

    func testLinearAdvanceMatrix() {
        let cases: [(RepeatMode, Int, Int?)] = [
            (.off, 0, 1), (.off, 2, 3), (.off, 4, nil),
            (.one, 0, 0), (.one, 2, 2), (.one, 4, 4),     // .one replays on natural end
            (.all, 0, 1), (.all, 2, 3), (.all, 4, 0),
        ]
        for (mode, from, expected) in cases {
            var q = linear(mode, at: from)
            XCTAssertEqual(q.advance(from: from, count: count), expected, "advance \(mode) from \(from)")
            XCTAssertEqual(q.currentIndex, expected ?? from)
        }
    }

    // MARK: - Shuffle on: next / advance

    func testShuffleNextFollowsOrderFromFirstAndMiddle() {
        for mode in RepeatMode.allCases {
            for pos in [0, 2] {
                var q = shuffled(mode, atPosition: pos)
                XCTAssertEqual(q.next(from: order[pos], count: count), order[pos + 1], "next \(mode) pos \(pos)")
                XCTAssertEqual(q.shufflePosition, pos + 1)
                XCTAssertEqual(q.currentIndex, order[pos + 1])
            }
        }
    }

    func testShuffleNextAtEndStopsUnlessRepeatAll() {
        for mode in [RepeatMode.off, .one] {
            var q = shuffled(mode, atPosition: 4)
            XCTAssertNil(q.next(from: order[4], count: count), "end of shuffle order stops for \(mode)")
            XCTAssertEqual(q.shufflePosition, 4, "cursor untouched on stop")
            XCTAssertEqual(q.shuffleOrder, order)
            XCTAssertEqual(q.currentIndex, order[4])
        }
    }

    func testShuffleNextAtEndWithRepeatAllReshufflesAndWraps() {
        var q = shuffled(.all, atPosition: 4)
        let next = q.next(from: order[4], count: count)
        XCTAssertEqual(q.shufflePosition, 0)
        XCTAssertEqual(q.shuffleOrder.sorted(), [0, 1, 2, 3, 4], "full reshuffle is a permutation")
        XCTAssertEqual(next, q.shuffleOrder[0])
        XCTAssertEqual(q.currentIndex, next)
    }

    func testShuffleAdvanceMatrix() {
        // .one replays the playing index without moving the cursor.
        for pos in [0, 2, 4] {
            var q = shuffled(.one, atPosition: pos)
            XCTAssertEqual(q.advance(from: order[pos], count: count), order[pos])
            XCTAssertEqual(q.shufflePosition, pos)
        }
        // .off: step, stop at end.
        var off = shuffled(.off, atPosition: 2)
        XCTAssertEqual(off.advance(from: order[2], count: count), order[3])
        off = shuffled(.off, atPosition: 4)
        XCTAssertNil(off.advance(from: order[4], count: count))
        // .all: step, wrap at end.
        var all = shuffled(.all, atPosition: 0)
        XCTAssertEqual(all.advance(from: order[0], count: count), order[1])
        all = shuffled(.all, atPosition: 4)
        let wrapped = all.advance(from: order[4], count: count)
        XCTAssertEqual(all.shufflePosition, 0)
        XCTAssertEqual(all.shuffleOrder.sorted(), [0, 1, 2, 3, 4], "reshuffle is a permutation")
        XCTAssertEqual(wrapped, all.shuffleOrder[0])
    }

    // MARK: - Shuffle on: previous

    func testShufflePreviousMatrix() {
        for mode in RepeatMode.allCases {
            // Middle / last step back one cursor slot.
            for pos in [2, 4] {
                var q = shuffled(mode, atPosition: pos)
                XCTAssertEqual(q.previous(from: order[pos], count: count), order[pos - 1], "prev \(mode) pos \(pos)")
                XCTAssertEqual(q.shufflePosition, pos - 1)
            }
            // First: .all wraps to the last slot; otherwise restart current.
            var q = shuffled(mode, atPosition: 0)
            let expectedPos = mode == .all ? 4 : 0
            XCTAssertEqual(q.previous(from: order[0], count: count), order[expectedPos], "prev \(mode) at start")
            XCTAssertEqual(q.shufflePosition, expectedPos)
            XCTAssertEqual(q.currentIndex, order[expectedPos])
        }
    }

    // MARK: - Load (setQueue / lir resume)

    func testLoadShuffleOnPinsCurrentFirst() {
        for index in [0, 2, 4] {
            var q = PlaybackQueue()
            q.shuffleEnabled = true
            q.load(count: count, index: index, displayArtistName: "A", api: api)
            XCTAssertEqual(q.shuffleOrder.first, index, "reshuffle keeps current first")
            XCTAssertEqual(q.shuffleOrder.sorted(), [0, 1, 2, 3, 4])
            XCTAssertEqual(q.shufflePosition, 0)
            XCTAssertEqual(q.currentIndex, index)
            XCTAssertEqual(q.displayArtistName, "A")
            XCTAssertNotNil(q.api)
        }
    }

    func testLoadShuffleOffClearsOrder() {
        var q = PlaybackQueue()
        q.load(count: 3, index: 1, displayArtistName: nil, api: api, shuffleOrder: [2, 1, 0], shufflePosition: 1)
        XCTAssertEqual(q.shuffleOrder, [])
        XCTAssertEqual(q.shufflePosition, 0)
        XCTAssertEqual(q.currentIndex, 1)
    }

    func testLoadRejectsSavedOrderThatDoesNotFit() {
        // Wrong count, cursor out of range, cursor not on index → fresh pinned order.
        let bad: [([Int], Int)] = [([0, 1, 2], 1), ([0, 3, 2, 1, 4], 7), ([0, 3, 2, 1, 4], 0)]
        for (saved, pos) in bad {
            var q = PlaybackQueue()
            q.shuffleEnabled = true
            q.load(count: count, index: 3, displayArtistName: nil, api: api, shuffleOrder: saved, shufflePosition: pos)
            XCTAssertEqual(q.shuffleOrder.first, 3, "saved \(saved)@\(pos) must be rebuilt")
            XCTAssertEqual(q.shufflePosition, 0)
        }
    }

    func testClearWipesQueueButKeepsPreferences() {
        var q = shuffled(.all, atPosition: 2)
        q.clear()
        XCTAssertNil(q.currentIndex)
        XCTAssertNil(q.api)
        XCTAssertNil(q.displayArtistName)
        XCTAssertEqual(q.shuffleOrder, [])
        XCTAssertEqual(q.shufflePosition, 0)
        XCTAssertTrue(q.shuffleEnabled)
        XCTAssertEqual(q.repeatMode, .all)
    }

    // MARK: - Toggle shuffle

    func testToggleShuffleOnPinsPlayingIndex() {
        var q = linear(.off, at: 3)
        q.toggleShuffle(playing: (count: count, index: 3))
        XCTAssertTrue(q.shuffleEnabled)
        XCTAssertEqual(q.shuffleOrder.first, 3)
        XCTAssertEqual(q.shuffleOrder.sorted(), [0, 1, 2, 3, 4])
        XCTAssertEqual(q.shufflePosition, 0)
    }

    func testToggleShuffleOnWithoutLibraryLeavesOrderAlone() {
        var q = PlaybackQueue()
        q.toggleShuffle(playing: nil)
        XCTAssertTrue(q.shuffleEnabled)
        XCTAssertEqual(q.shuffleOrder, [])
    }

    func testToggleShuffleOffClearsOrderKeepsIndex() {
        var q = shuffled(.off, atPosition: 2)
        q.toggleShuffle(playing: (count: count, index: order[2]))
        XCTAssertFalse(q.shuffleEnabled)
        XCTAssertEqual(q.shuffleOrder, [])
        XCTAssertEqual(q.shufflePosition, 0)
        XCTAssertEqual(q.currentIndex, order[2], "canonical index kept for natural-order resume")
    }

    // MARK: - Jump

    func testJumpMovesShuffleCursorToIndex() {
        var q = shuffled(.off, atPosition: 0)
        XCTAssertFalse(q.jump(to: 1, count: count))
        XCTAssertEqual(q.shufflePosition, order.firstIndex(of: 1))
        XCTAssertEqual(q.currentIndex, 1)
    }

    func testJumpShuffleOffOnlySetsIndex() {
        var q = linear(.off, at: 0)
        XCTAssertFalse(q.jump(to: 4, count: count))
        XCTAssertEqual(q.currentIndex, 4)
        XCTAssertEqual(q.shuffleOrder, [])
    }

    func testJumpRebuildsOrderWhenIndexMissing() {
        var q = PlaybackQueue()
        q.toggleShuffle(playing: nil)   // shuffle on, empty order
        XCTAssertTrue(q.jump(to: 2, count: count))
        XCTAssertEqual(q.shuffleOrder.first, 2)
        XCTAssertEqual(q.shufflePosition, 0)
    }

    // MARK: - Move

    func testMovePlayingIndexShift() {
        // (source, destination, playing, expected new playing)
        let cases: [(Int, Int, Int, Int)] = [
            (2, 4, 2, 4),   // playing track moved
            (0, 3, 2, 1),   // moved from before to after → shifts down
            (4, 1, 2, 3),   // moved from after to before → shifts up
            (3, 4, 2, 2),   // unrelated
        ]
        for (s, d, p, expected) in cases {
            var q = linear(.off, at: p)
            XCTAssertEqual(q.move(from: s, to: d, playingIndex: p), expected, "move \(s)→\(d) playing \(p)")
            XCTAssertEqual(q.currentIndex, expected)
        }
    }

    func testMoveRemapsShuffleOrderCursorStillOnPlayingTrack() {
        var q = shuffled(.off, atPosition: 1)        // playing canonical 0
        let newPlaying = q.move(from: 0, to: 3, playingIndex: 0)
        XCTAssertEqual(newPlaying, 3)
        XCTAssertEqual(q.shuffleOrder, [1, 3, 4, 0, 2])  // [2,0,4,1,3] remapped
        XCTAssertEqual(q.shuffleOrder[q.shufflePosition], newPlaying)
    }

    // parity-xzb: copy Android (MusicPlaybackCoordinator.moveQueueItem) —
    // Up Next reorder is off while shuffle is on.
    func testReorderOnlyWithShuffleOff() {
        XCTAssertTrue(linear(.off, at: 0).canReorder)
        XCTAssertFalse(shuffled(.off, atPosition: 0).canReorder)
    }
}
