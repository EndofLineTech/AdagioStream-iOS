import XCTest
@testable import AdagioStream

/// Program Guide screen (beads_mobilemusic-kev9): current/next selection (AC8)
/// and the playback queue handed to the player per grouping mode (AC5).
final class GuideSelectionTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(_ title: String, _ start: TimeInterval, _ end: TimeInterval) -> EPGEntry {
        EPGEntry(
            channelID: "c",
            title: title,
            start: now.addingTimeInterval(start),
            end: now.addingTimeInterval(end)
        )
    }

    // MARK: - AC8 current / next

    func testNilOrEmptyEntriesGiveNothing() {
        XCTAssertNil(GuideSelection.programs(from: nil, at: now).current)
        let empty = GuideSelection.programs(from: [], at: now)
        XCTAssertNil(empty.current)
        XCTAssertTrue(empty.next.isEmpty)
    }

    func testCurrentIsProgramContainingNow() {
        let result = GuideSelection.programs(
            from: [entry("Past", -7200, -3600), entry("Now", -600, 600), entry("Later", 600, 1200)],
            at: now
        )
        XCTAssertEqual(result.current?.title, "Now")
        XCTAssertEqual(result.next.map(\.title), ["Later"])
    }

    func testStartTimeIsInclusive() {
        let result = GuideSelection.programs(from: [entry("A", 0, 600)], at: now)
        XCTAssertEqual(result.current?.title, "A")
    }

    func testEndTimeIsExclusiveAndNextProgramTakesOver() {
        let entries = [entry("A", -600, 0), entry("B", 0, 600)]
        let result = GuideSelection.programs(from: entries, at: now)
        XCTAssertEqual(result.current?.title, "B", "A ends exactly now, so B is current")
        XCTAssertTrue(result.next.isEmpty)
    }

    func testProgramStartingExactlyNowIsNotNext() {
        let result = GuideSelection.programs(from: [entry("A", 0, 600), entry("B", 600, 1200)], at: now)
        XCTAssertEqual(result.next.map(\.title), ["B"])
    }

    func testGapHasNoCurrentButKeepsNext() {
        let result = GuideSelection.programs(
            from: [entry("Past", -1200, -600), entry("Soon", 300, 900)],
            at: now
        )
        XCTAssertNil(result.current)
        XCTAssertEqual(result.next.map(\.title), ["Soon"])
    }

    func testNextIsSortedByStartAndCappedAtThree() {
        let result = GuideSelection.programs(
            from: [entry("D", 4000, 5000), entry("B", 1000, 2000), entry("A", 1, 999), entry("C", 2000, 4000)],
            at: now
        )
        XCTAssertNil(result.current)
        XCTAssertEqual(result.next.map(\.title), ["A", "B", "C"])
    }

    func testOverlappingProgramsShowFirstMatch() {
        let result = GuideSelection.programs(from: [entry("First", -600, 600), entry("Second", -300, 300)], at: now)
        XCTAssertEqual(result.current?.title, "First")
    }

    func testResultChangesWhenClockAdvances() {
        let entries = [entry("A", -600, 100), entry("B", 100, 700)]
        XCTAssertEqual(GuideSelection.programs(from: entries, at: now).current?.title, "A")
        let later = now.addingTimeInterval(30)
        XCTAssertEqual(GuideSelection.programs(from: entries, at: later).current?.title, "A")
        XCTAssertEqual(GuideSelection.programs(from: entries, at: later.addingTimeInterval(70)).current?.title, "B")
    }

    // MARK: - VoiceOver label

    func testAccessibilityLabelFullAndEmpty() {
        let a = entry("The Archers", -60, 60)
        let b = entry("Front Row", 60, 120)
        let full = GuideSelection.accessibilityLabel(channelName: "BBC Radio 4", current: a, next: [b])
        XCTAssertEqual(
            full,
            "BBC Radio 4, now The Archers, \(a.start.shortTimeString) to \(a.end.shortTimeString), up next Front Row"
        )
        XCTAssertEqual(
            GuideSelection.accessibilityLabel(channelName: "X", current: nil, next: []),
            "X, No program data"
        )
        XCTAssertEqual(
            GuideSelection.accessibilityLabel(channelName: "X", current: nil, next: [b]),
            "X, No program data, up next Front Row"
        )
    }

    // MARK: - AC5 playback queue in every grouping mode

    @MainActor
    func testTappedGroupChannelsArePassedToPlayerInEveryGroupingMode() {
        func ch(_ id: String, group: String, provider: String) -> Channel {
            Channel(id: id, name: id, streamURL: URL(string: "https://e.com/\(id)")!, group: group, providerName: provider)
        }
        let channels = [
            ch("a", group: "News", provider: "P1"),
            ch("b", group: "News", provider: "P2"),
            ch("c", group: "Music", provider: "P1"),
            ch("d", group: "Music", provider: "P2"),
        ]
        let manager = ProviderManager(automaticallyLoad: false)
        manager.channels = channels

        for mode in ChannelGroupingMode.allCases {
            manager.channelGroupingMode = mode
            manager.rebuildVisibleGroups()
            XCTAssertFalse(manager.sortedVisibleGroups.isEmpty, "\(mode)")
            for group in manager.sortedVisibleGroups {
                let queue = GuideSelection.playbackQueue(for: group)
                XCTAssertFalse(queue.isEmpty, "\(mode) / \(group.name): empty queue")
                XCTAssertEqual(queue, group.channels, "\(mode) / \(group.name)")
                for channel in group.channels {
                    XCTAssertTrue(queue.contains(channel), "\(mode) / \(group.name): \(channel.id) missing")
                }
            }
        }
    }
}
