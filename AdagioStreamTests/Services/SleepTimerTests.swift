import XCTest
@testable import AdagioStream

/// The sleep timer's rules and copy, and `SleepTimerRunner` on a clock of
/// sound that only these tests move (docs/design/sleep-timer.md).
@MainActor
final class SleepTimerTests: XCTestCase {
    private var heard: TimeInterval = 0
    private var position: Double?
    private var output = "speaker"
    private var level: Float = 0.5
    private var gain: Float = 1
    private var fired: [SleepTimer] = []
    private var toasts: [String] = []
    private var runner: SleepTimerRunner!

    private let station: PlaybackSource = .radio(Channel(id: "r", name: "R", streamURL: URL(string: "http://127.0.0.1:1/r")!))
    private func track(_ id: String) -> PlaybackSource { .library(queue: [makeTrack(id: id, title: id)], index: 0) }
    private func book(_ id: String) -> PlaybackSource {
        .audiobook(Audiobook(id: id, libraryItemId: "item", libraryId: "L", title: id, updatedAt: 0))
    }

    override func setUp() async throws {
        runner = SleepTimerRunner(player: .init(
            heard: { [unowned self] in heard },
            bookPosition: { [unowned self] in position },
            systemVolume: { [unowned self] in (output, level) },
            setGain: { [unowned self] in gain = $0 },
            pause: { [unowned self] in
                fired.append($0)
                runner.playbackChanged(isActive: false)
            },
            toast: { [unowned self] in toasts.append($0) }))
        runner.itemChanged(to: station)
        runner.playbackChanged(isActive: true)
    }

    private func hear(_ seconds: TimeInterval) {
        heard += seconds
        runner.tick()
    }

    private func remaining() -> TimeInterval {
        guard case .countdown(let left, _) = runner.timer else { return -1 }
        return left
    }

    // MARK: Countdown and fade

    func testCountdownFadesPausesOnceAndGivesTheVolumeBack() {
        runner.choose(.minutes(5))
        XCTAssertEqual(runner.shown.label, "5:00")
        hear(1)
        XCTAssertEqual(runner.shown.label, "4:59")
        hear(289)
        XCTAssertEqual(gain, 1)
        hear(5)
        XCTAssertEqual(gain, 0.5, accuracy: 0.001)
        hear(4)
        XCTAssertEqual(gain, 0.1, accuracy: 0.001)
        XCTAssertEqual(fired, [])
        hear(1)
        XCTAssertEqual(fired.count, 1)
        XCTAssertEqual(runner.timer, .off)
        XCTAssertLessThan(gain, 0.2, "not loud again before the next play")
        hear(1)
        XCTAssertEqual(fired.count, 1)
        runner.playbackChanged(isActive: true)
        XCTAssertEqual(gain, 1)
        XCTAssertEqual(toasts, ["Sleep timer set for 5 minutes"], "firing says nothing")
    }

    /// However long the pause, and however late the tick after it.
    func testTimeWithoutSoundDoesNotCount() {
        runner.choose(.minutes(5))
        hear(60)
        runner.playbackChanged(isActive: false)
        for _ in 0..<1000 { runner.tick() }
        XCTAssertEqual(remaining(), 240, accuracy: 0.001)
        runner.playbackChanged(isActive: true)
        runner.tick()
        XCTAssertEqual(remaining(), 240, accuracy: 0.001)
        XCTAssertEqual(fired, [])
    }

    func testPauseDuringTheFadeGoesOnFromThere() {
        runner.choose(.minutes(5))
        hear(294)
        XCTAssertEqual(gain, 0.6, accuracy: 0.001)
        runner.playbackChanged(isActive: false)
        XCTAssertLessThanOrEqual(gain, 0.61, "the sound that is still on its way out stays quiet")
        runner.playbackChanged(isActive: true)
        XCTAssertEqual(gain, 0.6, accuracy: 0.001)
        XCTAssertEqual(remaining(), 6, accuracy: 0.001)
    }

    func testAnotherChoiceDuringTheFadeGivesTheVolumeBackAtOnce() {
        for choice in [SleepTimer.off, .minutes(15)] {
            runner.choose(.minutes(5))
            hear(295)
            XCTAssertEqual(gain, 0.5, accuracy: 0.001)
            runner.choose(choice)
            XCTAssertEqual(gain, 1)
            XCTAssertEqual(runner.timer, choice)
        }
        XCTAssertEqual(fired, [])
    }

    func testStoppingDuringTheFade() {
        runner.choose(.minutes(5))
        hear(295)
        runner.playbackChanged(isActive: false)
        runner.playbackStopped()
        XCTAssertEqual(runner.timer, .off)
        XCTAssertEqual(toasts.count, 1, "stopping says nothing")
        runner.itemChanged(to: station)
        runner.playbackChanged(isActive: true)
        XCTAssertEqual(gain, 1)
    }

    /// S20. A route has a volume of its own, so a change of route is no choice.
    func testTheListenersVolumeEndsTheFadeButNotTheTimer() {
        runner.choose(.minutes(5))
        hear(293)
        output = "headphones"
        level = 0.9
        hear(1)
        XCTAssertEqual(gain, 0.6, accuracy: 0.001)
        level = 0.8
        hear(1)
        XCTAssertEqual(gain, 1)
        hear(4)
        XCTAssertEqual(gain, 1)
        hear(1)
        XCTAssertEqual(fired.count, 1)
    }

    func testAnotherStationDuringTheFadeIsNotFaded() {
        let other: PlaybackSource = .radio(Channel(id: "o", name: "O", streamURL: URL(string: "http://127.0.0.1:1/o")!))
        runner.choose(.minutes(5))
        hear(295)
        runner.itemChanged(to: station)
        XCTAssertEqual(gain, 0.5, accuracy: 0.001, "the same one, reconnecting")
        runner.itemChanged(to: other)
        XCTAssertEqual(gain, 1)
        hear(4)
        XCTAssertEqual(gain, 1)
        hear(1)
        XCTAssertEqual(fired.count, 1)
    }

    /// By itself, as far as anyone can tell.
    func testTheFadeGoesOnIntoTheNextTrack() {
        runner.itemChanged(to: track("a"))
        runner.choose(.minutes(5))
        hear(295)
        runner.itemChanged(to: track("b"))
        hear(1)
        XCTAssertEqual(gain, 0.4, accuracy: 0.001)
    }

    // MARK: Items

    func testACountdownSurvivesEverySwitchAndAnItemTimerNone() {
        runner.choose(.minutes(30))
        for source in [track("a"), book("b"), station] { runner.itemChanged(to: source) }
        XCTAssertEqual(runner.timer, .minutes(30))
        for timer in [SleepTimer.endOfTrack, .endOfEpisode, .endOfChapter(end: 9)] {
            runner.itemChanged(to: book("b"))
            runner.choose(timer)
            runner.itemChanged(to: book("b"))
            XCTAssertEqual(runner.timer, timer)
            runner.itemChanged(to: book("c"))
            XCTAssertEqual(runner.timer, .off)
            XCTAssertEqual(toasts.last, "Sleep timer turned off")
        }
    }

    func testItemKeyIgnoresTheQueue() {
        let a = makeTrack(id: "a", title: "A"), b = makeTrack(id: "b", title: "B")
        let before = SleepTimer.itemKey(.library(queue: [a, b], index: 0))
        XCTAssertEqual(before, SleepTimer.itemKey(.library(queue: [b, a], index: 1)))
        XCTAssertNotEqual(before, SleepTimer.itemKey(.library(queue: [a, b], index: 1)))
    }

    func testEndOfChapterFiresAtItsEndWhileHeard() {
        runner.itemChanged(to: book("b"))
        runner.choose(.endOfChapter(end: 100))
        position = 99.9
        hear(0.2)
        XCTAssertEqual(fired, [])
        position = 100.1
        runner.tick()
        XCTAssertEqual(fired, [], "nothing heard: a call")
        hear(0.2)
        XCTAssertEqual(fired, [.endOfChapter(end: 100)])
        XCTAssertEqual(gain, 1)
    }

    /// S4. The player reports the old position for a moment after a seek.
    func testSeekingRetargetsTheChapter() {
        runner.itemChanged(to: book("b"))
        runner.choose(.endOfChapter(end: 300))
        position = 250
        hear(0.2)
        runner.retargetChapter(end: 100)
        hear(0.2)
        XCTAssertEqual(runner.timer, .endOfChapter(end: 100))
        position = 50
        hear(2)
        position = 100
        hear(0.2)
        XCTAssertEqual(fired, [.endOfChapter(end: 100)])
    }

    func testSeekingIntoAGapTurnsOnlyEndOfChapterOff() {
        runner.itemChanged(to: book("b"))
        runner.choose(.endOfChapter(end: 300))
        runner.retargetChapter(end: nil)
        XCTAssertEqual(runner.timer, .off)
        XCTAssertEqual(toasts.last, "Sleep timer turned off")
        runner.choose(.minutes(5))
        runner.retargetChapter(end: nil)
        XCTAssertEqual(runner.timer, .minutes(5))
    }

    func testNothingToTimeWithNothingPlaying() {
        runner.playbackStopped()
        runner.choose(.minutes(5))
        XCTAssertEqual(runner.timer, .off)
        XCTAssertEqual(toasts, [])
    }

    // MARK: Copy

    func testPill() {
        func label(_ seconds: TimeInterval) -> String { SleepTimer.countdown(remaining: seconds, minutes: 60).label }
        XCTAssertEqual(SleepTimer.off.label, "Sleep timer")
        XCTAssertEqual(label(3600), "1:00:00")
        XCTAssertEqual(label(1798.2), "29:59")
        XCTAssertEqual(label(41.1), "0:42")
        XCTAssertEqual(SleepTimer.endOfChapter(end: 1).label, "End of chapter")
        XCTAssertEqual(SleepTimer.endOfEpisode.label, "End of episode")
        XCTAssertEqual(SleepTimer.endOfTrack.label, "End of track")
    }

    func testSpokenPill() {
        func spoken(_ seconds: TimeInterval) -> String { SleepTimer.countdown(remaining: seconds, minutes: 60).spokenLabel }
        XCTAssertEqual(SleepTimer.off.spokenLabel, "Sleep timer, off")
        XCTAssertEqual(spoken(1741), "Sleep timer, 30 minutes remaining")
        XCTAssertEqual(spoken(60), "Sleep timer, 1 minute remaining")
        XCTAssertEqual(spoken(59), "Sleep timer, less than a minute remaining")
        XCTAssertEqual(SleepTimer.endOfChapter(end: 1).spokenLabel, "Sleep timer, end of chapter")
    }

    func testToasts() {
        runner.choose(.off)
        runner.choose(.minutes(30))
        runner.choose(.endOfChapter(end: 1))
        runner.choose(.endOfEpisode)
        runner.choose(.endOfTrack)
        XCTAssertEqual(toasts, [
            "Sleep timer off", "Sleep timer set for 30 minutes",
            "Playback will pause at the end of this chapter",
            "Playback will pause at the end of this episode",
            "Playback will pause at the end of this track",
        ])
    }
}
