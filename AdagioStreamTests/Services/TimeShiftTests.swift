import XCTest
@testable import AdagioStream

/// Time-shift decisions, copy and store (docs/design/time-shift-buffer.md).
/// Pure logic and a temp file: no player, no network.
final class TimeShiftTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    // MARK: Delay

    func testDelayIsTheSumOfPausesUpToTheCap() {
        XCTAssertEqual(TimeShift.delay(pauses: 1.9), 0, "a quick pause is still live (E18)")
        XCTAssertEqual(TimeShift.delay(pauses: 90), 90)
        XCTAssertEqual(TimeShift.delay(pauses: 180), 120)
    }

    func testSavedAudio() {
        XCTAssertNil(TimeShift.saved(pauses: 0, heldSince: t0, edge: at(1.9)))
        XCTAssertEqual(TimeShift.saved(pauses: 0, heldSince: t0, edge: at(45)), 45)
        XCTAssertEqual(TimeShift.saved(pauses: 60, heldSince: t0, edge: at(30)), 90, "pausing again while behind adds up")
        XCTAssertEqual(TimeShift.saved(pauses: 60, heldSince: t0, edge: at(90)), 120)
        XCTAssertEqual(TimeShift.saved(pauses: 60, heldSince: t0, edge: at(-5)), 55, "capture died before this pause")
        XCTAssertEqual(TimeShift.saved(pauses: 300, heldSince: t0, edge: at(-250)), 50, "died long ago: what is left, not the delay")
        XCTAssertNil(TimeShift.saved(pauses: 300, heldSince: t0, edge: at(-299)), "all but used up")
        XCTAssertEqual(TimeShift.saved(pauses: 0, heldSince: t0, edge: at(90), window: 40), 40, "cut short by the byte cap")
    }

    func testResume() {
        func resume(pauses: TimeInterval, held: TimeInterval, alive: Bool = true) -> TimeShift.Resume {
            TimeShift.resume(pauses: pauses, heldSince: t0, edge: at(held), cushion: 8, playerAlive: alive)
        }
        XCTAssertEqual(resume(pauses: 0, held: 110), .unpause)
        XCTAssertEqual(resume(pauses: 60, held: 60), .unpause)
        XCTAssertEqual(resume(pauses: 60, held: 61), .reopenCapped(at: at(61 - 128)))
        XCTAssertEqual(resume(pauses: 0, held: 300, alive: false), .reopenCapped(at: at(300 - 128)))
        XCTAssertEqual(resume(pauses: 20, held: 30, alive: false), .reopen(at: at(-28)), "player died: where the listener stopped")
        XCTAssertEqual(resume(pauses: 300, held: -250), .unpause, "a second pause on a frozen buffer")
        XCTAssertEqual(TimeShift.resume(pauses: 0, heldSince: t0, edge: at(90), window: 40, cushion: 8, playerAlive: true),
                       .reopenCapped(at: at(42)))
        XCTAssertEqual(TimeShift.resume(pauses: 0, heldSince: t0, edge: at(90), window: 1, cushion: 8, playerAlive: true), .live)
    }

    func testIdleLimitIsFifteenMinutes() {
        XCTAssertFalse(TimeShift.idleLimitReached(heldSince: t0, now: at(899)))
        XCTAssertTrue(TimeShift.idleLimitReached(heldSince: t0, now: at(900)))
    }

    // MARK: Drops

    func testStallAndStarvationLimits() {
        XCTAssertEqual(TimeShift.stallLimit(segmentTarget: nil), 10)
        XCTAssertEqual(TimeShift.stallLimit(segmentTarget: 6), 18)
        XCTAssertNil(TimeShift.starvationLimit(delay: 0, cushion: 8), "live only rebuffers")
        XCTAssertEqual(TimeShift.starvationLimit(delay: 30, cushion: 8), 38)
        XCTAssertEqual(TimeShift.starvationLimit(delay: 3, cushion: 2), 10)
    }

    /// Finding 5: credit is earned by bytes received, not by what is stored.
    func testOneRetryPerDropUnlessItDelivered() {
        XCTAssertEqual(TimeShift.retryDelay(behind: true, connectedFor: 60, receivedSinceRetry: nil), 2)
        XCTAssertEqual(TimeShift.retryDelay(behind: false, connectedFor: 60, receivedSinceRetry: nil), 0)
        XCTAssertEqual(TimeShift.retryDelay(behind: false, connectedFor: 1, receivedSinceRetry: 5000), 2, "no tight loop")
        XCTAssertNil(TimeShift.retryDelay(behind: true, connectedFor: 60, receivedSinceRetry: 4095))
        XCTAssertEqual(TimeShift.retryDelay(behind: true, connectedFor: 60, receivedSinceRetry: 4096), 2)
    }

    // MARK: Copy (spec §7)

    func testStatusCopyIsExact() {
        XCTAssertEqual(TimeShift.statusLine(.held(.paused, saved: 45.9)), "Paused · 0:45 saved")
        XCTAssertEqual(TimeShift.statusLine(.held(.paused, saved: 120)), "Paused · 2:00 saved")
        XCTAssertEqual(TimeShift.statusLine(.held(.interrupted, saved: 20)), "Interrupted · 0:20 saved")
        XCTAssertEqual(TimeShift.statusLine(.behind(80)), "1:20 behind live")
        XCTAssertEqual(TimeShift.statusLine(.held(.paused, saved: nil)), "Paused")
    }

    func testSpokenCopy() {
        XCTAssertEqual(TimeShift.spokenStatus(.behind(80)), "1 minute 20 seconds behind live")
        XCTAssertEqual(TimeShift.spokenStatus(.behind(120)), "2 minutes behind live")
        XCTAssertEqual(TimeShift.spokenStatus(.behind(61)), "1 minute 1 second behind live")
        XCTAssertEqual(TimeShift.spokenStatus(.behind(45)), "45 seconds behind live")
    }

    func testGrowingBufferChangesAtMostEveryFiveSecondsForScreenReaders() {
        XCTAssertEqual(TimeShift.spokenStatus(.held(.paused, saved: 45)), TimeShift.spokenStatus(.held(.paused, saved: 49.9)))
        XCTAssertEqual(TimeShift.spokenStatus(.held(.paused, saved: 50)), "Paused, 50 seconds saved")
        XCTAssertEqual(TimeShift.coarse(.behind(83)), .behind(83), "a fixed delay stays exact")
        for hold in [TimeShift.Hold.paused, .interrupted] {
            let early = TimeShift.Status.held(hold, saved: 4.9)
            XCTAssertEqual(TimeShift.spokenStatus(early), "Paused", "never 0 seconds")
            XCTAssertEqual(TimeShift.statusLine(TimeShift.coarse(early)), "Paused", "never 0:00")
        }
        XCTAssertEqual(TimeShift.statusLine(TimeShift.coarse(.held(.interrupted, saved: 5))), "Interrupted · 0:05 saved")
    }

    // MARK: Store

    private let rate = 16_000  // bytes per second, 128 kbps

    /// Second n of the broadcast is `rate` bytes of this value.
    private func value(_ second: Int) -> UInt8 { UInt8(second % 250 + 1) }

    private func fill(_ store: TimeShiftStore, seconds: Range<Int>) {
        for second in seconds {
            for half in 1...2 {
                let result = store.append(Data(repeating: value(second), count: rate / 2), at: at(Double(second) + Double(half) / 2))
                XCTAssertEqual(result, .stored)
            }
        }
    }

    private func makeStore(buffer: TimeInterval = 8, directory: URL = FileManager.default.temporaryDirectory) -> TimeShiftStore {
        TimeShiftStore(buffer: buffer, directory: directory, now: t0)
    }

    private func read(_ store: TimeShiftStore, _ offset: Int64, isFirst: Bool = false) -> Data? {
        if case .data(let data) = store.read(at: offset, isFirst: isFirst, isOpen: { true }) { return data }
        return nil
    }

    /// Reads everything, as a live player would.
    private func drain(_ store: TimeShiftStore) {
        var offset = store.snapshot.received - store.snapshot.stored
        while offset < store.snapshot.received, let data = read(store, offset) { offset += Int64(data.count) }
    }

    func testLiveListeningStaysInMemoryAndKeepsOnlyTheCushion() {
        let store = makeStore()
        for second in 0..<120 {
            fill(store, seconds: second..<second + 1)
            drain(store)
        }
        XCTAssertFalse(store.snapshot.isOnDisk)
        XCTAssertLessThan(store.snapshot.stored, Int64(21 * rate))
        XCTAssertGreaterThanOrEqual(store.snapshot.stored, Int64(17 * rate), "cushion plus slack")
        XCTAssertEqual(store.snapshot.received, Int64(120 * rate))
    }

    func testUnreadAudioIsNeverDroppedWhileLive() {
        let store = makeStore()
        fill(store, seconds: 0..<60)
        XCTAssertEqual(read(store, 0)?.first, value(0))
    }

    func testPausingMovesToAnUnlinkedFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(directory: dir)
        fill(store, seconds: 0..<5)
        XCTAssertTrue(store.keep())
        fill(store, seconds: 5..<8)
        XCTAssertTrue(store.snapshot.isOnDisk)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [], "nothing left behind after a crash")
        XCTAssertEqual(read(store, Int64(2 * rate))?.first, value(2))
        XCTAssertEqual(read(store, Int64(6 * rate))?.first, value(6))
    }

    /// E17.
    func testNoRoomForAFileReportsNoBuffer() {
        let store = makeStore(directory: URL(fileURLWithPath: "/nonexistent-dir"))
        fill(store, seconds: 0..<5)
        XCTAssertFalse(store.keep())
    }

    func testLittleFreeSpaceReportsNoBufferOrKeepsWhatWasSaved() {
        var free = 63 << 20
        let store = TimeShiftStore(buffer: 8, now: t0, freeBytes: { free })
        fill(store, seconds: 0..<5)
        XCTAssertFalse(store.keep())
        XCTAssertEqual(store.snapshot.received, Int64(5 * rate), "goes on in memory")
        free = 65 << 20
        XCTAssertTrue(store.keep())
        fill(store, seconds: 5..<6)
        free = 63 << 20
        XCTAssertEqual(store.append(Data(count: 100), at: at(20)), .full)
        XCTAssertTrue(store.canPlay(from: 0))
    }

    /// A stream too fast for two minutes in the cap keeps less, and a listener
    /// at the far end of the window still finds the audio there.
    func testByteCapShortensTheWindow() {
        let store = TimeShiftStore(buffer: 8, now: t0, maxBytes: Int64(60 * rate))
        fill(store, seconds: 0..<1)
        XCTAssertEqual(store.window, 120)
        XCTAssertTrue(store.keep())
        fill(store, seconds: 1..<200)
        XCTAssertLessThan(store.allocatedBytes, Int64(60 * rate) + 400_000)
        XCTAssertEqual(store.window, 60 - 8 - 10, accuracy: 1)
        let oldest = store.startOffset(at: at(200 - store.window - 8))
        XCTAssertTrue(store.canPlay(from: oldest))
        fill(store, seconds: 200..<205)
        XCTAssertTrue(store.canPlay(from: oldest), "not cut off right away")
    }

    func testLiveHLSRunningDryIsCountedOncePerGap() {
        let store = TimeShiftStore(buffer: 0.2)
        store.setSegments(preroll: 0.3, target: 1)
        let pipe = LivePipe(store: store, from: 0)
        defer { pipe?.close() }
        for gap in 1...2 {
            _ = store.append(Data(count: 10), at: Date())
            Thread.sleep(forTimeInterval: 0.15)
            XCTAssertEqual(store.liveStarvations, gap - 1)
            Thread.sleep(forTimeInterval: 0.6)
            XCTAssertEqual(store.liveStarvations, gap)
        }
        store.isBehind = true
        _ = store.append(Data(count: 10), at: Date())
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(store.liveStarvations, 2, "not while behind")
    }

    /// Ten minutes paused must occupy about two minutes of disk, and the oldest
    /// two minutes plus cushion must still be there.
    func testWindowRollsWhilePaused() {
        let store = makeStore()
        fill(store, seconds: 0..<1)
        XCTAssertTrue(store.keep())
        fill(store, seconds: 1..<600)
        XCTAssertLessThan(store.allocatedBytes, Int64(138 * rate) + 400_000)
        let offset = store.startOffset(at: at(600 - 128 + 0.6))  // a position may map up to one packet early
        XCTAssertEqual(read(store, offset)?.first, value(472))
        XCTAssertFalse(store.canPlay(from: 0), "rolled away")
    }

    /// Finding 6.
    func testDiscardFreesTheDiskAtOnceWhoeverHoldsTheStore() {
        let store = makeStore()
        XCTAssertTrue(store.keep())
        fill(store, seconds: 0..<60)
        XCTAssertGreaterThan(store.allocatedBytes, 900_000)
        store.discard()
        XCTAssertEqual(store.allocatedBytes, 0)
        XCTAssertEqual(store.append(Data(count: 10), at: at(61)), .full)
    }

    /// Finding 3: the clock runs on while iOS has the app suspended, the stored
    /// audio doesn't.
    func testEdgeStopsAtTheLastByteAndAStartIsNeverPastIt() {
        let store = makeStore()
        XCTAssertTrue(store.keep())
        fill(store, seconds: 0..<30)
        XCTAssertEqual(store.edge(now: at(39)), at(39), "data flows")
        XCTAssertEqual(store.edge(now: at(400)), at(30))
        XCTAssertLessThanOrEqual(store.startOffset(at: at(400)), store.snapshot.received)
        XCTAssertEqual(store.append(Data(count: 100), at: at(400)), .full, "a hole in the broadcast ends the recording")
        XCTAssertEqual(store.snapshot.received, Int64(30 * rate))
        XCTAssertTrue(store.canPlay(from: 0), "what was saved still plays (E9)")
    }

    /// Finding 1: the old limit was 5 s, a hole of 20 s froze the buffer.
    func testAReconnectPauseDoesNotEndTheRecording() {
        let store = makeStore()
        XCTAssertTrue(store.keep())
        fill(store, seconds: 0..<30)
        XCTAssertEqual(store.append(Data(count: 100), at: at(60)), .stored)
    }

    func testFasterThanRealTimeIsNotLive() {
        let store = makeStore()
        let chunk = Data(count: 4 << 20)
        var results: [TimeShiftStore.AppendResult] = []
        for _ in 0..<9 { results.append(store.append(chunk, at: t0)) }
        XCTAssertEqual(results.last, .notLive)
        XCTAssertTrue(store.snapshot.isOnDisk, "more than 4 MB doesn't stay in memory")
    }

    /// A relay that delivers 10 s at a time: positions inside a burst map to
    /// the matching byte, not to the start of the next burst.
    func testBurstyArrivalIsInterpolated() {
        let store = makeStore()
        for burst in 0..<4 { _ = store.append(Data(count: 10 * rate), at: at(Double(burst) * 10)) }
        XCTAssertEqual(Double(store.startOffset(at: at(15))), Double(15 * rate), accuracy: Double(rate))
    }

    func testReaderStopsAtADiscontinuityAndTheNextOneStartsThere() {
        let store = makeStore()
        fill(store, seconds: 0..<1)
        _ = store.append(Data(repeating: 9, count: 100), at: at(2), discontinuity: true)
        store.finish()
        guard case .data(let data) = store.read(at: 0, isFirst: true, isOpen: { true }) else { return XCTFail("no data") }
        XCTAssertEqual(data.count, rate)
        guard case .discontinuity = store.read(at: Int64(rate), isFirst: false, isOpen: { true }) else { return XCTFail("no break") }
        XCTAssertEqual(read(store, Int64(rate), isFirst: true), Data(repeating: 9, count: 100))
        guard case .over = store.read(at: Int64(rate + 100), isFirst: false, isOpen: { true }) else { return XCTFail("not over") }
    }

    func testStarvationEndsAReaderOnlyWhenALimitIsSet() {
        let store = TimeShiftStore(buffer: 2)
        _ = store.append(Data(count: 10), at: Date())
        let ended = expectation(description: "reader gave up")
        Thread.detachNewThread {
            if case .starved = store.read(at: 10, isFirst: false, isOpen: { true }) { ended.fulfill() }
        }
        Thread.sleep(forTimeInterval: 0.5)
        store.starvationLimit = 1
        wait(for: [ended], timeout: 2)
    }

    // MARK: Pipe

    private func readAll(_ fd: Int32) -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while case let count = Darwin.read(fd, &buffer, buffer.count), count > 0 { data.append(contentsOf: buffer.prefix(count)) }
        return data
    }

    func testPipeDeliversEverythingThenEnds() throws {
        let store = makeStore()
        fill(store, seconds: 0..<20)
        store.finish()
        let pipe = try XCTUnwrap(LivePipe(store: store, from: Int64(rate)))
        let data = readAll(pipe.readEnd.fd)
        XCTAssertEqual(data.count, 19 * rate)
        XCTAssertEqual(data.first, value(1))
        XCTAssertEqual(pipe.end, .over)
    }

    /// A paused player doesn't read. Closing must not wait for it.
    func testClosingAFullPipe() throws {
        let store = makeStore()
        fill(store, seconds: 0..<20)
        let full = try XCTUnwrap(LivePipe(store: store, from: 0))
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertNil(full.end)
        full.close()
        for _ in 0..<100 where full.end == nil { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(full.end, .over)
    }
}
