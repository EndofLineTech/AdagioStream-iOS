#if os(iOS)
import AVFoundation
import XCTest
@testable import AdagioStream

/// Time-shift state transitions on the real AudioPlayerService (spec §5). The
/// stream is an unroutable local port and buffer contents are appended by hand;
/// audible output needs a device.
@MainActor
final class TimeShiftPlayerTests: XCTestCase {
    private let service = AudioPlayerService.shared
    private let channel = Channel(id: "ts", name: "TS", streamURL: URL(string: "http://127.0.0.1:1/stream")!)

    override func setUp() async throws {
        service.stopFromUser()
        service.audiobookSession = nil
        service.currentChannel = channel
        service.playbackSource = .radio(channel)
        service.isActiveSession = true
    }

    override func tearDown() async throws {
        service.pendingPlayWorkItem?.cancel()
        service.pendingPlayWorkItem = nil
        service.stopFromUser()
        service.releaseReconnectGuard()
        service.error = nil
    }

    /// Puts `seconds` of audio in the held buffer, as if the pause began then.
    private func hold(_ kind: TimeShift.Hold = .paused, seconds: Int, now: Date = Date()) throws {
        let start = now.addingTimeInterval(-Double(seconds))
        service.timeShiftBuffer.startCapture(for: channel, from: start)
        let store = try XCTUnwrap(service.timeShiftBuffer.store)
        for second in 1...seconds { _ = store.append(Data(count: 16_000), at: start.addingTimeInterval(Double(second))) }
        service.isActiveSession = false
        service.radioHold = .init(kind: kind, since: start, position: start)
        service.refreshTimeShiftStatus(now: now)
    }

    func testPauseKeepsTheStationAndRecords() {
        service.listeningStartDate = Date().addingTimeInterval(-60)
        service.pause()
        XCTAssertEqual(service.radioHold?.kind, .paused)
        XCTAssertEqual(service.currentChannel?.id, channel.id)
        XCTAssertNotNil(service.timeShiftBuffer.store)
        XCTAssertFalse(service.isTimeShifted, "no LIVE pill until there is a usable buffer (E18)")
        XCTAssertEqual(service.statusText, "Paused")
        XCTAssertNil(service.listeningStartDate, "paused time doesn't count as listening")
        XCTAssertEqual(service.accumulatedListeningTime, 60, accuracy: 1)
    }

    /// AC21: the sleep timer's way in.
    func testPauseWithoutBufferingRecordsNothing() {
        service.pause(bufferingRadio: false)
        XCTAssertEqual(service.radioHold?.kind, .paused)
        XCTAssertNil(service.timeShiftBuffer.store)
        XCTAssertEqual(service.statusText, "Paused")
    }

    func testPauseWithoutBufferingDropsAnExistingBuffer() throws {
        try hold(seconds: 30)
        service.pause(bufferingRadio: false)
        XCTAssertNil(service.timeShiftBuffer.store)
        XCTAssertFalse(service.isTimeShifted)
    }

    func testHeldBufferShowsStatusAndLive() throws {
        try hold(seconds: 45)
        XCTAssertEqual(service.statusText, "Paused · 0:45 saved")
        XCTAssertTrue(service.isTimeShifted)
    }

    func testPausingTwiceKeepsTheBuffer() throws {
        try hold(seconds: 45)
        let store = service.timeShiftBuffer.store
        service.pause()
        XCTAssertTrue(service.timeShiftBuffer.store === store)
        XCTAssertTrue(service.isTimeShifted)
    }

    func testIdleLimitDropsBufferAndPill() throws {
        try hold(seconds: 45)
        service.tickHold(now: Date().addingTimeInterval(15 * 60))
        XCTAssertNil(service.timeShiftBuffer.store)
        XCTAssertFalse(service.isTimeShifted)
        XCTAssertEqual(service.statusText, "Paused")
        XCTAssertFalse(service.resumeFromBuffer(), "next play is live")
    }

    func testPlayResumesFromBufferAndLiveLeavesIt() throws {
        try hold(seconds: 80)
        service.resume()
        XCTAssertEqual(service.statusText, "1:20 behind live")
        XCTAssertTrue(service.isTimeShifted)
        XCTAssertNil(service.radioHold)
        XCTAssertNotNil(service.listeningStartDate, "buffer listening counts")
        XCTAssertNotNil(service.timeShiftBuffer.store, "capture continues while behind")

        service.skipToLive()
        XCTAssertNil(service.behindLive)
        XCTAssertNil(service.timeShiftBuffer.store)
        XCTAssertFalse(service.isTimeShifted)
        XCTAssertEqual(service.currentChannel?.id, channel.id)
    }

    /// AC10: no auto-resume keeps the buffer for the user's Play.
    func testInterruptionWithoutResumeBecomesPausedWithBuffer() async throws {
        try await postInterruption(.began)
        XCTAssertEqual(service.radioHold?.kind, .interrupted)
        XCTAssertNotNil(service.timeShiftBuffer.store, "capture starts when the interruption begins")
        let store = service.timeShiftBuffer.store

        // A Siri-initiated call posts a second .began.
        try await postInterruption(.began)
        XCTAssertTrue(service.timeShiftBuffer.store === store)

        try await postInterruption(.ended)
        XCTAssertEqual(service.radioHold?.kind, .paused)
        XCTAssertTrue(service.timeShiftBuffer.store === store)
        XCTAssertNil(service.interruptedSource)
        XCTAssertEqual(service.currentChannel?.id, channel.id)
    }

    /// E12: pausing during an interruption cancels the auto-resume.
    func testPauseDuringInterruptionStaysPaused() async throws {
        try await postInterruption(.began)
        service.pause()
        XCTAssertEqual(service.radioHold?.kind, .paused)
        XCTAssertNotNil(service.timeShiftBuffer.store)
        try await postInterruption(.ended, shouldResume: true)
        try await Task.sleep(nanoseconds: 800_000_000)  // past the 0.5 s resume delay
        XCTAssertEqual(service.radioHold?.kind, .paused)
    }

    /// E14, AC18: CarPlay disconnect.
    func testStopDiscardsTheBuffer() throws {
        try hold(.interrupted, seconds: 30)
        service.stopAndClearInterruption()
        XCTAssertNil(service.timeShiftBuffer.store)
        XCTAssertNil(service.radioHold)
        XCTAssertFalse(service.isTimeShifted)
    }

    /// E7, AC13.
    func testSwitchingChannelDiscardsTheBuffer() throws {
        try hold(seconds: 30)
        service.play(channel: Channel(id: "ts2", name: "TS2", streamURL: URL(string: "http://127.0.0.1:1/other")!))
        XCTAssertNil(service.timeShiftBuffer.store)
        XCTAssertNil(service.radioHold)
        XCTAssertFalse(service.isTimeShifted)
    }

    private func postInterruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = false) async throws {
        let before = service.interruptionBeganCount + service.interruptionEndedCount
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if shouldResume { info[AVAudioSessionInterruptionOptionKey] = AVAudioSession.InterruptionOptions.shouldResume.rawValue }
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification,
                                        object: AVAudioSession.sharedInstance(), userInfo: info)
        for _ in 0..<200 where service.interruptionBeganCount + service.interruptionEndedCount == before {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotEqual(service.interruptionBeganCount + service.interruptionEndedCount, before, "handler never ran")
    }
}
#endif
