import XCTest
@testable import AdagioStream

/// Time-shift window, copy and store (docs/design/time-shift-buffer.md).
/// Pure logic and a temp file: no player, no network.
final class TimeShiftTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    // MARK: Window

    func testShortPauseResumesWhereItStopped() {
        XCTAssertEqual(TimeShift.resumePosition(stoppedAt: t0, edge: at(30)), t0)
        XCTAssertEqual(TimeShift.resumePosition(stoppedAt: t0, edge: at(120)), t0)
        XCTAssertEqual(TimeShift.delay(from: t0, to: at(30)), 30)
    }

    func testLongPauseResumesAtMostTwoMinutesBehind() {
        XCTAssertEqual(TimeShift.resumePosition(stoppedAt: t0, edge: at(180)), at(60))
        XCTAssertEqual(TimeShift.delay(from: t0, to: at(180)), 120)
    }

    /// AC5: 1:00 behind, pause 30 s → 1:30; pause 2 min more → 2:00.
    func testPausingAgainWhileBehindAddsUpToTheCap() {
        // Paused at 0, played at 60, listened 100 s: heard up to broadcast time 100 at wall time 160.
        let heard = at(100)
        XCTAssertEqual(TimeShift.delay(from: heard, to: at(190)), 90)
        XCTAssertEqual(TimeShift.delay(from: at(150), to: at(150 + 90 + 120)), 120)
    }

    func testMinimumBuffer() {
        XCTAssertFalse(TimeShift.isUsable(saved: 1.9, bytes: 100_000))
        XCTAssertFalse(TimeShift.isUsable(saved: 30, bytes: 4095))
        XCTAssertTrue(TimeShift.isUsable(saved: 2, bytes: 4096))
    }

    func testIdleLimitIsFifteenMinutes() {
        XCTAssertFalse(TimeShift.idleLimitReached(heldSince: t0, now: at(899)))
        XCTAssertTrue(TimeShift.idleLimitReached(heldSince: t0, now: at(900)))
    }

    func testHeardDurationTrustsOnlyAPlausibleVLCClock() {
        XCTAssertEqual(TimeShift.heardDuration(vlcTimeMs: 9_200, wallClock: 10), 9.2)
        XCTAssertEqual(TimeShift.heardDuration(vlcTimeMs: -1, wallClock: 10), 10)
        XCTAssertEqual(TimeShift.heardDuration(vlcTimeMs: 50_000, wallClock: 10), 10, "ahead of real time")
        XCTAssertEqual(TimeShift.heardDuration(vlcTimeMs: 1_000, wallClock: 60), 60, "stuck clock")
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
    }

    // MARK: Formats

    func testOnlySelfSynchronisingStreamsAreBuffered() {
        let mp3 = Data([0xFF, 0xFB, 0x90, 0x00, 0, 0, 0, 0])
        XCTAssertTrue(TimeShift.canBuffer(mimeType: "audio/mpeg", firstBytes: mp3))
        XCTAssertTrue(TimeShift.canBuffer(mimeType: "audio/aacp", firstBytes: mp3))
        XCTAssertTrue(TimeShift.canBuffer(mimeType: "video/mp2t", firstBytes: Data([0x47, 0x40, 0x00])))
        XCTAssertTrue(TimeShift.canBuffer(mimeType: nil, firstBytes: Data([0x12, 0x34])), "a live join can start mid-frame")
        XCTAssertFalse(TimeShift.canBuffer(mimeType: "application/vnd.apple.mpegurl", firstBytes: mp3))
        XCTAssertFalse(TimeShift.canBuffer(mimeType: "application/octet-stream", firstBytes: Data("#EXTM3U\n".utf8)))
        XCTAssertFalse(TimeShift.canBuffer(mimeType: "application/ogg", firstBytes: mp3))
        XCTAssertFalse(TimeShift.canBuffer(mimeType: nil, firstBytes: Data("OggS".utf8)))
        XCTAssertFalse(TimeShift.canBuffer(mimeType: nil, firstBytes: Data([0, 0, 0, 24]) + Data("ftypisom".utf8)))
    }

    // MARK: Store

    private let rate = 16_000  // bytes per second, 128 kbps

    /// Second n of the broadcast is `rate` bytes of this value. Never 0, which
    /// is what dropped audio reads as.
    private func value(_ second: Int) -> UInt8 { UInt8(second % 250 + 1) }

    private func fill(_ store: TimeShiftStore, seconds: Range<Int>) {
        for second in seconds {
            let half = Data(repeating: value(second), count: rate / 2)
            XCTAssertTrue(store.append(half, at: at(Double(second) + 0.5)))
            XCTAssertTrue(store.append(half, at: at(Double(second) + 1)))
        }
    }

    // Positions below sit mid-second: the mapping may start up to one network
    // packet early (here 0.5 s), so nothing is lost.

    private func read(_ stream: InputStream, _ count: Int) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count), got = 0
        while got < count {
            let n = buffer.withUnsafeMutableBufferPointer { stream.read($0.baseAddress! + got, maxLength: count - got) }
            guard n > 0 else { break }
            got += n
        }
        return Array(buffer.prefix(got))
    }

    func testStoreLeavesNoFileBehind() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try XCTUnwrap(TimeShiftStore(start: t0, directory: dir))
        fill(store, seconds: 0..<2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
        XCTAssertEqual(store.snapshot.bytes, Int64(2 * rate))
    }

    func testStoreCannotOpenReportsNoBuffer() {
        XCTAssertNil(TimeShiftStore(start: t0, directory: URL(fileURLWithPath: "/nonexistent-dir")))
    }

    func testReadsFromTheRequestedPosition() throws {
        let store = try XCTUnwrap(TimeShiftStore(start: t0))
        fill(store, seconds: 0..<30)
        let stream = try XCTUnwrap(store.makeStream(from: at(10.6)))
        XCTAssertEqual(read(stream, 100), [UInt8](repeating: value(10), count: 100))
    }

    /// Ten minutes of audio must occupy about two minutes of disk, and the
    /// oldest two minutes must still be there.
    func testWindowRolls() throws {
        let store = try XCTUnwrap(TimeShiftStore(start: t0))
        fill(store, seconds: 0..<600)
        let window = Int64(135 * rate)
        XCTAssertLessThan(store.allocatedBytes, window + 200_000)
        XCTAssertGreaterThanOrEqual(store.snapshot.bytes, Int64(120 * rate))
        let stream = try XCTUnwrap(store.makeStream(from: at(480.6)))
        XCTAssertEqual(read(stream, 100), [UInt8](repeating: value(480), count: 100))
    }

    /// Nothing the reader still needs is dropped while it plays behind live.
    func testHeadNeverPassesTheReader() throws {
        let store = try XCTUnwrap(TimeShiftStore(start: t0))
        fill(store, seconds: 0..<60)
        let stream = try XCTUnwrap(store.makeStream(from: t0))
        fill(store, seconds: 60..<300)
        XCTAssertEqual(read(stream, rate), [UInt8](repeating: value(0), count: rate))
        stream.close()
        fill(store, seconds: 300..<310)
        XCTAssertLessThan(store.allocatedBytes, Int64(135 * rate) + 200_000, "closing the reader lets the window roll")
    }

    /// A relay that delivers 10 s at a time: positions inside a burst map to
    /// the matching byte, not to the start of the next burst.
    func testBurstyArrivalIsInterpolated() throws {
        let store = try XCTUnwrap(TimeShiftStore(start: t0))
        for burst in 0..<4 { XCTAssertTrue(store.append(Data(count: 10 * rate), at: at(Double(burst) * 10))) }
        XCTAssertEqual(Double(store.byteOffset(at: at(15))), Double(15 * rate), accuracy: Double(rate))
    }

    func testReaderDrainsThenEndsWhenCaptureIsOver() throws {
        let store = try XCTUnwrap(TimeShiftStore(start: t0))
        fill(store, seconds: 0..<3)
        let stream = try XCTUnwrap(store.makeStream(from: t0))
        store.finish()
        XCTAssertEqual(read(stream, 10 * rate).count, 3 * rate)
        XCTAssertFalse(store.append(Data(count: 1), at: at(4)))
    }

    /// VLC's stop() joins the thread that sits in read().
    func testCloseUnblocksAWaitingRead() throws {
        let store = try XCTUnwrap(TimeShiftStore(start: t0))
        fill(store, seconds: 0..<1)
        let stream = try XCTUnwrap(store.makeStream(from: t0))
        XCTAssertEqual(read(stream, rate).count, rate)
        let ended = expectation(description: "read returned")
        let started = Date()
        Thread.detachNewThread { [self] in
            XCTAssertEqual(read(stream, 1).count, 0)
            ended.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.2)
        stream.close()
        wait(for: [ended], timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testLateCloseOfAnOldReaderKeepsTheNewOne() throws {
        let store = try XCTUnwrap(TimeShiftStore(start: t0))
        fill(store, seconds: 0..<10)
        let old = try XCTUnwrap(store.makeStream(from: t0))
        old.close()
        let new = try XCTUnwrap(store.makeStream(from: at(5.6)))
        old.close()
        XCTAssertEqual(read(new, 1), [value(5)])
    }

    func testABroadcastHoleFreezesTheBuffer() throws {
        let store = try XCTUnwrap(TimeShiftStore(start: t0))
        fill(store, seconds: 0..<30)
        XCTAssertFalse(store.append(Data(count: 100), at: at(300)), "app was suspended for minutes")
        XCTAssertTrue(store.snapshot.finished)
        XCTAssertEqual(store.snapshot.lastArrival, at(30))
    }
}
