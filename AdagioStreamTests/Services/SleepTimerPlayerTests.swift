#if os(iOS)
import AVFoundation
import Combine
import MediaPlayer
import os
import SwiftUI
import XCTest
@testable import AdagioStream

/// The sleep timer on the real AudioPlayerService with libVLC. The clock is
/// what `TestSpeaker` pulls, so a countdown of one second is one second heard.
@MainActor
final class SleepTimerPlayerTests: XCTestCase {
    private let service = AudioPlayerService.shared
    private var speaker: TestSpeaker!
    private var server: LocalStreamServer!
    private var audio = Data()
    private var previousBuffer: TimeInterval = 8
    private let length = 14.04
    /// The server drops every connection.
    private let noSignal = OSAllocatedUnfairLock(initialState: false)
    /// It sends only the first half of "/long", 42 s, and "/longer", 421 s.
    /// With "-unsized" it doesn't say how much there is.
    private let isCutShort = OSAllocatedUnfairLock(initialState: false)
    /// After what it sends of "/long", it keeps the connection open and sends nothing more.
    private let goesQuiet = OSAllocatedUnfairLock(initialState: false)
    /// How much of "/long" it sends then, unless it is cut short.
    private let quietPart = OSAllocatedUnfairLock(initialState: 0.5)
    /// The only access token it takes, nil for any.
    private let validToken = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// It refuses every part of "/range" but the start, and to refresh a token.
    private let refusesSeeks = OSAllocatedUnfairLock(initialState: false)
    /// It takes queued places (the batch update); else it answers 404.
    private let takesBatches = OSAllocatedUnfairLock(initialState: false)
    /// It holds back the failed open of "broken" while this is set.
    private let holdsBroken = OSAllocatedUnfairLock(initialState: false)
    /// It holds back the open of "waiting" while this is set, then opens it.
    private let holdsWaiting = OSAllocatedUnfairLock(initialState: false)
    /// Token checks, counted from 0. It keeps those in `held` waiting.
    private struct Checks { var count = 0, held = 0..<0 }
    private let checks = OSAllocatedUnfairLock(initialState: Checks())
    private let defaultsName = "sleep-timer-tests"
    /// The waits before each try to open the next episode, and the try that is due.
    private var retryWaits: [TimeInterval] = []
    private var nextTry: (@MainActor () -> Void)?
    private var previousRetry: ((TimeInterval, @escaping @MainActor () -> Void) -> Void)?
    private var previousAccountExists: (@MainActor (String) -> Bool)?
    private var wasLogging = false

    override func setUp() async throws {
        wasLogging = DebugLogger.shared.isEnabled
        DebugLogger.shared.isEnabled = true  // for `dueTry` to show on CI (beads_mobilemusic-134b)
        ABSPlaceSalt.useFixedForTests()
        LastPlayedItem.defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        service.stopFromUser()
        service.audiobookSession = nil
        service.retirePlayer()  // the old one's last state change may still come
        service.lastTeardownTime = .distantPast
        service.lastPathTransition = .distantPast
        service.otherAudioPlayingOverride = false
        service.applyQueuePreferences(repeatMode: .off, shuffleEnabled: false)
        retryWaits = []
        nextTry = nil
        previousRetry = service.retryNextAfter
        previousAccountExists = service.accountExists
        service.accountExists = { _ in true }
        service.retryNextAfter = { [unowned self] wait, run in
            MainActor.assumeIsolated {
                retryWaits.append(wait)
                nextTry = run
            }
        }
        previousBuffer = service.bufferDuration
        service.updateBufferDuration(1)
        speaker = TestSpeaker()
        let audio = try Data(contentsOf: fixture)
        self.audio = audio
        server = LocalStreamServer { [noSignal, isCutShort, goesQuiet, quietPart, validToken, refusesSeeks, checks, takesBatches, holdsBroken, holdsWaiting] connection in
            let path = connection.request.path
            if path.contains("/me/progress/") {
                let number = checks.withLock { $0.count += 1; return $0.count - 1 }
                while checks.withLock({ $0.held.contains(number) }), !connection.isHungUp { usleep(5_000) }
            }
            if noSignal.withLock({ $0 }) { return }
            if let token = validToken.withLock({ $0 }) {
                if path.hasSuffix("/auth/refresh") {
                    usleep(300_000)
                    if refusesSeeks.withLock({ $0 }) { return _ = connection.head("401 Unauthorized", ["Content-Length: 0"]) }
                    let reply = "{\"accessToken\": \"\(token)\", \"refreshToken\": \"r\"}"
                    return connection.reply(Data(reply.utf8), type: "application/json")
                }
                let isAllowed = path.contains("token=\(token)") || connection.request.headers["authorization"] == "Bearer \(token)"
                if !isAllowed, path.contains("late") { usleep(2_500_000) }
                guard isAllowed else { return _ = connection.head("401 Unauthorized", ["Content-Length: 0"]) }
            }
            if path.hasSuffix("/sync") {
                if path.contains("/held") { usleep(1_000_000) }  // a slow network
                let status = path.contains("expired") ? "404 Not Found" : path.contains("failing") ? "503 Service Unavailable" : "200 OK"
                return _ = connection.head(status, ["Content-Length: 0"])
            }
            if path.hasSuffix("/play") || path.contains("/play/") {
                if path.contains("broken") {
                    while holdsBroken.withLock({ $0 }), !connection.isHungUp { usleep(5_000) }
                    return
                }
                if path.contains("slow") { usleep(500_000) }
                while path.contains("waiting"), holdsWaiting.withLock({ $0 }), !connection.isHungUp { usleep(5_000) }
                return connection.reply(Data(Self.freshSession.utf8), type: "application/json")
            }
            if let range = path.range(of: "/api/items/"), path.contains("include=progress") {  // an item, with this user's progress
                let id = path[range.upperBound...].prefix { $0 != "?" }
                let reply = #"{"id":"\#(id)","userMediaProgress":{"isFinished":\#(id.contains("finished"))}}"#
                return connection.reply(Data(reply.utf8), type: "application/json")
            }
            if let range = path.range(of: "/api/items/"), !path[range.upperBound...].contains("/") {  // the queue's item check
                return connection.reply(Data(#"{"id":"\#(path[range.upperBound...])"}"#.utf8), type: "application/json")
            }
            if path.hasSuffix("/batch/update"), takesBatches.withLock({ $0 }) { return _ = connection.head("200 OK", ["Content-Length: 0"]) }
            if path.contains("/me/progress/finished/") {  // a finished episode
                return connection.reply(Data(#"{"currentTime": 42, "progress": 1, "isFinished": true}"#.utf8), type: "application/json")
            }
            if path.contains("/me/progress/") { return _ = connection.head("404 Not Found", ["Content-Length: 0"]) }
            if path.contains("slow") { usleep(700_000) }
            guard connection.request.method == "GET" else { return _ = connection.head() }
            if path.hasPrefix("/range") {  // 421 s, and the player can seek in it
                let isM4B = path.contains("m4b")
                let long = isM4B ? Self.m4b : Data(Array(repeating: audio, count: 30).joined())
                let from = connection.request.headers["range"].flatMap { Int($0.drop { !$0.isNumber }.prefix { $0.isNumber }) } ?? 0
                if from > 0, refusesSeeks.withLock({ $0 }) { return _ = connection.head("401 Unauthorized", ["Content-Length: 0"]) }
                guard from < long.count else { return _ = connection.head("416 Range Not Satisfiable", ["Content-Length: 0"]) }
                connection.head("206 Partial Content", ["Content-Type: audio/\(isM4B ? "mp4" : "mpeg")", "Accept-Ranges: bytes", "Content-Length: \(long.count - from)",
                                                        "Content-Range: bytes \(from)-\(long.count - 1)/\(long.count)"])
                connection.stream(long.dropFirst(from).withUnsafeBytes { Data($0) }, bytesPerSecond: 40_000, burst: 3)
                return
            }
            if path.hasPrefix("/long") {
                let long = Data(Array(repeating: audio, count: path.hasPrefix("/longer") ? 30 : 3).joined())
                connection.head("200 OK", ["Content-Type: audio/mpeg"] + (path.contains("unsized") ? [] : ["Content-Length: \(long.count)"]))
                let quiet = goesQuiet.withLock { $0 }
                let part = isCutShort.withLock { $0 } ? 0.5 : quiet ? quietPart.withLock { $0 } : 1
                connection.send(long.prefix(Int(Double(long.count) * part)))
                while quiet, !connection.isHungUp { usleep(50_000) }
            } else if connection.request.path.contains("live") {
                connection.head("200 OK", ["Content-Type: audio/mpeg"])
                connection.stream(audio + audio + audio, bytesPerSecond: 8000, burst: 2)
            } else {
                connection.reply(audio, type: "audio/mpeg")
            }
        }
    }

    override func tearDown() async throws {
        defer { ABSPlaceSalt.restoreForTests() }
        DebugLogger.shared.isEnabled = wasLogging
        service.stopFromUser()
        if let previousRetry { service.retryNextAfter = previousRetry }
        if let previousAccountExists { service.accountExists = previousAccountExists }
        service.releaseReconnectGuard()
        service.error = nil
        service.otherAudioPlayingOverride = nil
        service.outputLatencyOverride = nil
        service.sessionAvailableOverride = nil
        service.callActiveOverride = nil
        service.applyQueuePreferences(repeatMode: .off, shuffleEnabled: false)
        service.updateBufferDuration(previousBuffer)
        speaker?.close()
        server?.stop()
        UserDefaults(suiteName: defaultsName)?.removePersistentDomain(forName: defaultsName)
        LastPlayedItem.defaults = .standard
    }

    // MARK: Helpers

    /// Three files of 14.04 s, one chapter each.
    nonisolated private static let freshSession = """
        {"id": "fresh", "currentTime": 0, "duration": 42.12, "audioTracks": [
        {"index": 0, "startOffset": 0, "duration": 14.04, "contentUrl": "/file"},
        {"index": 1, "startOffset": 14.04, "duration": 14.04, "contentUrl": "/file"},
        {"index": 2, "startOffset": 28.08, "duration": 14.04, "contentUrl": "/file"}], "chapters": []}
        """

    /// 421 s of a tone. What tells a player where everything is comes last.
    nonisolated private static let m4b: Data = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sleep-timer-tests.m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        autoreleasepool {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000]
            guard let file = try? AVAudioFile(forWriting: url, settings: settings),
                  let second = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44_100) else { return }
            second.frameLength = 44_100
            for i in 0..<44_100 { second.floatChannelData?[0][i] = 0.2 * sin(Float(i) * 2 * .pi * 440 / 44_100) }
            for _ in 0..<421 { try? file.write(from: second) }
        }
        return (try? Data(contentsOf: url)) ?? Data()
    }()

    private var fixture: URL { Bundle(for: Self.self).url(forResource: "live-radio-fixture", withExtension: "mp3")! }
    private var host: URL { server.url("") }
    private var timer: SleepTimer { service.sleepTimer.timer }
    private var gain: Float { AudioOutput.shared.gain }
    private var trackRequests: Int { server.requests.filter { $0.path.contains("stream") }.count }

    private var remaining: TimeInterval {
        guard case .countdown(let left, _) = timer else { return -1 }
        return left
    }

    private func wait(_ timeout: TimeInterval = 8, _ what: @autoclosure () -> String = "", line: UInt = #line, until done: () -> Bool) async throws {
        // Counted in looks, not by the clock. What the app has queued behind a
        // main thread that hung for seconds still gets its turn before the end.
        var left = timeout
        while !done(), left > 0 {
            let start = Date()
            try await Task.sleep(nanoseconds: 20_000_000)
            left -= min(Date().timeIntervalSince(start), 0.1)
        }
        XCTAssertTrue(done(), "timed out \(what()); timer=\(timer) error=\(service.error ?? "none") player=\(service.mediaPlayer.state.rawValue) queued=\(VLCAudioCallbackBridge.bufferedFrames)", line: line)
    }

    private func waitForSound(line: UInt = #line) async throws {
        speaker.clear()
        try await wait(8, "for sound", line: line) { speaker.seconds > 0.3 && service.isPlaying }
    }

    /// The place is where the sound since `start` has got to. A moment after a
    /// hang it may still be older.
    private func waitForPlace(from start: Double, accuracy: Double, _ what: String = "", line: UInt = #line) async throws {
        try await wait(2, "for the place, \(what) \(service.audiobookGlobalTime) vs \(start) + \(speaker.seconds) heard", line: line) {
            abs(service.audiobookGlobalTime - start - speaker.seconds) < accuracy
        }
    }

    private func assertSilent(for seconds: Double, _ what: String = "", line: UInt = #line) async throws {
        speaker.clear()
        try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        XCTAssertEqual(speaker.seconds, 0, what, line: line)
        XCTAssertFalse(service.isPlaying, what, line: line)
    }

    private func playRadio(_ id: String = "live", line: UInt = #line) async throws {
        service.play(channel: Channel(id: id, name: id, streamURL: server.url("/\(id)")))
        try await waitForSound(line: line)
    }

    private func playTracks(line: UInt = #line) async throws {
        let api = NavidromeAPI(host: host, username: "u", password: "p")
        service.setQueue([makeTrack(id: "a", title: "A"), makeTrack(id: "b", title: "B")], startIndex: 0, via: api)
        try await waitForSound(line: line)
    }

    private func playBook(_ chapterEnds: [Double], gapBefore: Double = 0, kind: AudiobookSessionKind = .book, files: Int = 2,
                          at start: Double = 0, path: String? = nil, length: Double = 14.04, line: UInt = #line) async throws {
        try openBook(chapterEnds, gapBefore: gapBefore, kind: kind, files: files, at: start, path: path, length: length)
        try await wait(line: line) { speaker.seconds > 0.3 && service.isPlaying }
    }

    /// Files of `length` seconds each: local, or at `path` on the server.
    private func openBook(_ chapterEnds: [Double], gapBefore: Double = 0, kind: AudiobookSessionKind = .book, files: Int = 2,
                          at start: Double = 0, path: String? = nil, length: Double = 14.04,
                          sessionID: String = "open", item: String = "sleep-test") throws {
        let parts: [AudiobookTimeline.File] = (0..<files).map { index in
            .init(index: index, startOffset: Double(index) * length, duration: length, contentPath: path ?? fixture.path)
        }
        var chapters: [AudiobookChapter] = []
        for (index, end) in chapterEnds.enumerated() {
            let begin: Double = index == 0 ? 0 : chapterEnds[index - 1] + gapBefore
            chapters.append(AudiobookChapter(id: "\(index)", bookId: "b", title: "Chapter \(index + 1)", start: begin, end: end))
        }
        let auth = AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: "pid",
                                      loadTokens: { _ in .init(accessToken: "t", refreshToken: "t") }, saveTokens: { _, _ in }, clearTokens: { _ in })
        let timeline = AudiobookTimeline(files: parts, chapters: chapters)
        let located = try XCTUnwrap(timeline.locate(global: start))
        let book = Audiobook(id: "b", libraryItemId: item, libraryId: "L", title: "Book", updatedAt: 0)
        service.audiobookSession = AudiobookSession(
            book: book, sessionID: path == nil ? "" : sessionID, timeline: timeline, api: AudiobookshelfAPI(host: host, auth: auth),
            startFile: located.file, startGlobalTime: start, isOffline: path == nil, kind: kind)
        service.currentAudiobook = book
        service.audiobookDuration = timeline.totalDuration
        service.audiobookGlobalTime = start
        service.currentChapter = timeline.chapter(at: start)
        speaker.clear()
        service.loadAudiobookFile(located.file, fileOffset: located.fileOffset)
    }

    private func countDown(_ seconds: TimeInterval) {
        service.sleepTimer.choose(.countdown(remaining: seconds, minutes: 5))
    }

    private func waitForFire(_ timeout: TimeInterval = 8, line: UInt = #line) async throws {
        try await wait(timeout, "for the fire", line: line) { timer == .off && !service.isActiveSession }
    }

    private func post(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = false) async throws {
        let before = service.interruptionBeganCount + service.interruptionEndedCount
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if shouldResume { info[AVAudioSessionInterruptionOptionKey] = AVAudioSession.InterruptionOptions.shouldResume.rawValue }
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), userInfo: info)
        try await wait(2) { service.interruptionBeganCount + service.interruptionEndedCount != before }
    }

    // MARK: Countdown

    /// AC3, AC6, S19.
    func testRadioFiresWithoutSavingAudioAndPlaysLiveAtFullVolume() async throws {
        try await playRadio()
        countDown(1.5)
        XCTAssertLessThan(gain, 0.2)
        try await waitForFire()
        XCTAssertNil(service.liveStream)
        XCTAssertEqual(service.statusText, "Paused")
        XCTAssertFalse(service.isTimeShifted)
        try await assertSilent(for: 0.5)
        service.resume()
        try await waitForSound()
        XCTAssertEqual(gain, 1)
        XCTAssertEqual(service.radioDelay, 0)
    }

    /// AC16, AC17, S10.
    func testOnlyTheListenerStartsSoundAfterAFire() async throws {
        for kind in ["radio", "track", "book"] {
            service.lastTeardownTime = .distantPast
            switch kind {
            case "radio": try await playRadio()
            case "track": try await playTracks()
            default: try await playBook([length])
            }
            countDown(0.5)
            try await waitForFire()
            let startup = Channel(id: "startup", name: "Startup", streamURL: server.url("/live"))
            XCTAssertFalse(service.playStartupStation(startup, in: [startup]), kind)
            XCTAssertNotEqual(service.currentChannel?.id, "startup", kind)
            XCTAssertTrue(service.hasActivePlayback, kind)  // what CarPlay's resume looks at
            try await post(.began)
            try await post(.ended, shouldResume: true)
            NotificationCenter.default.post(
                name: AVAudioSession.silenceSecondaryAudioHintNotification, object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionSilenceSecondaryAudioHintTypeKey: AVAudioSession.SilenceSecondaryAudioHintType.end.rawValue])
            service.lastPathReconnectTime = .distantPast
            service.networkPathMonitor.onTransition?("test")
            service.recoverStaleInterruption()
            service.syncState()
            try await assertSilent(for: 1.5, kind)
            service.resume()
            try await waitForSound()
            XCTAssertEqual(gain, 1, kind)
            service.stopFromUser()
        }
    }

    /// AC4, S9, S11.
    func testPauseAndCallsFreezeTheCountdown() async throws {
        try await playRadio()
        // The sound heard is the timer's clock: two seconds of it each time, or
        // a slow machine plays on through a hang to the fire (beads_mobilemusic-de4r).
        // No limit while it should be silent, so the silence is real.
        speaker.allowance = 2
        countDown(9.5)
        try await waitForSound()
        service.pause()
        speaker.allowance = nil
        service.sleepTimer.tick()
        let left = remaining
        XCTAssertGreaterThan(left, 0)
        XCTAssertLessThan(left, 9.5)
        try await assertSilent(for: 1)
        XCTAssertEqual(remaining, left, accuracy: 0.001)
        speaker.allowance = 2
        service.resume()
        try await waitForSound()
        XCTAssertEqual(gain, Float(remaining / 10), accuracy: 0.03, "goes on fading from there")
        XCTAssertLessThan(remaining, left)
        try await post(.began)
        speaker.allowance = nil
        service.sleepTimer.tick()
        let atCall = remaining
        try await assertSilent(for: 1)
        XCTAssertEqual(remaining, atCall, accuracy: 0.001)
        try await post(.ended, shouldResume: true)
        try await wait { remaining < atCall - 0.2 }
    }

    /// AC5, S2.
    func testSwitchingDuringTheFade() async throws {
        try await playBook([length])
        countDown(6)
        try await waitForSound()
        let before = gain
        XCTAssertLessThan(before, 0.6)
        service.lastTeardownTime = .distantPast
        service.play(channel: Channel(id: "next", name: "Next", streamURL: server.url("/live")))
        // The book is cut off by now, or it would be loud again.
        XCTAssertEqual(VLCAudioCallbackBridge.bufferedFrames, 0)
        XCTAssertEqual(gain, 1)
        try await waitForSound()
        XCTAssertEqual(gain, 1, "no more fade: the listener is awake")
        try await waitForFire()
        XCTAssertEqual(service.currentChannel?.id, "next")
        XCTAssertNotNil(service.radioHold)
    }

    /// The next track follows by itself: the listener may well be asleep.
    func testTheFadeGoesOnIntoTheNextTrack() async throws {
        try await playTracks()
        service.seek(to: 12.5)
        countDown(5)
        try await wait { service.currentTrack?.id == "b" && service.isPlaying }
        try await waitForSound()
        XCTAssertLessThan(gain, 0.5)
        try await waitForFire()
        XCTAssertEqual(service.currentTrack?.id, "b")
    }

    /// S12, and the next play is loud again.
    func testStoppingDuringTheFade() async throws {
        try await playRadio()
        countDown(5)
        service.stopFromUser()
        XCTAssertEqual(timer, .off)
        service.lastTeardownTime = .distantPast
        try await playRadio()
        XCTAssertEqual(gain, 1)
    }

    /// S1, AC19, and a Pause command later on (earbuds taken out).
    func testOnDemandKeepsItsPlace() async throws {
        try await playTracks()
        service.seek(to: 5)
        try await waitForSound()
        countDown(1)
        try await waitForFire()
        let elapsed = service.trackElapsed
        XCTAssertEqual(elapsed, 5 + speaker.seconds, accuracy: 1)
        try await assertSilent(for: 0.5)
        service.pause()
        XCTAssertEqual(service.trackElapsed, elapsed, accuracy: 0.05)
        speaker.clear()
        service.resume()
        try await wait { service.isPlaying && service.trackElapsed > elapsed + 0.5 }
        XCTAssertLessThan(service.trackElapsed, elapsed + speaker.seconds + 2)

        try await playBook([length], at: 5)
        countDown(1)
        try await waitForFire()
        let position = service.audiobookGlobalTime
        XCTAssertEqual(position, 5 + speaker.seconds, accuracy: 1)
        try await assertSilent(for: 0.5)
        service.pause()
        XCTAssertEqual(service.audiobookGlobalTime, position)
        XCTAssertEqual(service.audiobookCurrentGlobalTime, position, "what is synced")
        speaker.clear()
        service.resume()
        try await wait { service.isPlaying && service.audiobookGlobalTime > position + 0.5 }
        XCTAssertLessThan(service.audiobookGlobalTime, position + speaker.seconds + 2)
    }

    /// One file per chapter: a place at the very end of a file can't be reopened.
    func testFiringInTheLastMomentOfAFile() async throws {
        try await playBook([length, length * 2], at: 12.5)
        countDown(1)
        try await waitForFire()
        XCTAssertEqual(service.audiobookGlobalTime, length, accuracy: 0.001)
        try await assertSilent(for: 0.5)
        service.resume()
        try await waitForSound()
        XCTAssertNil(service.error)
        XCTAssertEqual(service.audiobookSession?.currentFile.index, 1)
        XCTAssertEqual(gain, 1)
    }

    /// The next file was already on its way when the timer fired.
    func testAFileThatWasLoadingDoesNotStartAfterAFire() async throws {
        try await playBook([length, length * 2])
        let file = try XCTUnwrap(service.audiobookSession?.timeline.files.last)
        let session = try XCTUnwrap(service.audiobookSession)
        service.audiobookSession = AudiobookSession(
            book: session.book, sessionID: "", timeline: session.timeline, api: session.api,
            startFile: session.currentFile, startGlobalTime: 0)
        service.loadAudiobookFile(file, fileOffset: 0)
        service.sleepPause(.minutes(5))
        try await assertSilent(for: 1)
    }

    func testAPlaybackErrorKeepsTheTimer() async throws {
        server.stop()
        server = LocalStreamServer { $0.head("403 Forbidden") }
        service.play(channel: Channel(id: "gone", name: "Gone", streamURL: server.url("/live")))
        service.sleepTimer.choose(.minutes(5))
        try await wait { service.error != nil }
        XCTAssertEqual(timer, .minutes(5))
    }

    /// A long call has paused the track in place (emso), which is waiting to come back, when
    /// the car connects.
    func testStartupStationLeavesAnInterruptedTrackAlone() async throws {
        try await playTracks()
        try await post(.began)
        try await wait(4, "for the long-call pause") { !service.isActiveSession }
        XCTAssertEqual(service.currentTrack?.id, "a", "still loaded")
        let startup = Channel(id: "startup", name: "Startup", streamURL: server.url("/live"))
        XCTAssertFalse(service.playStartupStation(startup, in: [startup]), "during the call")
        try await post(.ended, shouldResume: true)
        XCTAssertFalse(service.playStartupStation(startup, in: [startup]), "just after it")
        try await waitForSound()
        XCTAssertEqual(service.currentTrack?.id, "a")
        XCTAssertNil(service.currentChannel)
        service.stopFromUser()
        XCTAssertTrue(service.playStartupStation(startup, in: [startup]), "nothing left to wait for")
    }

    // MARK: Played to the end

    /// 5.04 s at 8000 bytes a second, every frame whole.
    private var clip: Data { audio.prefix(40_320) }

    /// The next one starts, or everything stops, only after the last sound.
    func testTracksAreHeardToTheEnd() async throws {
        let clip = self.clip
        server.stop()
        server = LocalStreamServer { $0.reply(clip, type: "audio/mpeg") }
        let api = NavidromeAPI(host: host, username: "u", password: "p")
        service.setQueue([makeTrack(id: "a", title: "A"), makeTrack(id: "b", title: "B")], startIndex: 0, via: api)
        speaker.clear()
        // What has been heard at the very moment of each change, however late the test sees it.
        var changes: [Double] = []
        let index: (PlaybackSource?) -> Int? = { if case .library(_, let index)? = $0 { index } else { nil } }
        let changed = service.$playbackSource.map(index).removeDuplicates().dropFirst().sink { [unowned self] _ in
            changes.append(speaker.seconds)
        }
        defer { changed.cancel() }
        try await wait(30, "for the end") { !service.hasActivePlayback }
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes.first ?? 0, 5.04, accuracy: 0.15)
        XCTAssertEqual(changes.last ?? 0, 10.08, accuracy: 0.3)
    }

    /// AirPlay is a second or two behind what we have handed over.
    func testTheOutputIsNotStoppedBeforeTheLastSoundIsOut() async throws {
        service.outputLatencyOverride = 1.5
        try await playTracks()
        service.playNextInQueue()
        try await waitForSound()
        service.seek(to: 11)
        try await wait(12, "for the end of the queue") { !service.hasActivePlayback }
        let silence = Date().timeIntervalSince(try XCTUnwrap(speaker.lastSound))
        XCTAssertGreaterThan(silence, 1.3)
    }

    /// The output runs but takes nothing.
    func testTheEndComesWithoutAnOutputThatPlaysIt() async throws {
        try await playTracks()
        service.seek(to: 11)
        try await wait(12, "for the player to end") { service.hasPlayerEnded }
        speaker.close()
        try await wait(12, "for the next track") { service.currentTrack?.id == "b" }
    }

    func testBooksEpisodesAndDirectStationsAreHeardToTheEnd() async throws {
        let clip = self.clip
        server.stop()
        // hrrk: a station's end is retried after asking the server (HEAD); a refusal ends it, so it plays once.
        server = LocalStreamServer { $0.request.method == "HEAD" ? _ = $0.head("403 Forbidden") : $0.reply(clip, type: "audio/mpeg") }
        let context = PodcastPlaybackContext(libraryItemId: "sleep-test", showTitle: "Show", episodes: [])
        for kind in [AudiobookSessionKind.book, .podcast(episodeId: "b", context: context)] {
            try await playBook([], kind: kind, files: 1, path: "/clip", length: 5.04)
            try await wait(12, "for the end") { service.audiobookSession == nil }
            XCTAssertEqual(speaker.seconds, 5.04, accuracy: 0.15)
            service.stopFromUser()
        }
        service.lastTeardownTime = .distantPast
        service.directStations = [server.url("/live")]
        defer { service.directStations = [] }
        speaker.clear()
        service.play(channel: Channel(id: "d", name: "D", streamURL: server.url("/live")))
        try await wait(12) { speaker.seconds > 3 && !service.isPlaying && VLCAudioCallbackBridge.bufferedFrames == 0 }
        XCTAssertEqual(speaker.seconds, 5.04, accuracy: 0.15)
    }

    /// The controls work while the last of a track is still playing.
    func testSkippingAndPausingInTheLastSecond() async throws {
        try await playTracks()
        service.seek(to: 11)
        try await wait(8, "for the player to end") { service.hasPlayerEnded }
        XCTAssertEqual(service.currentTrack?.id, "a")
        XCTAssertTrue(service.isPlaying)
        service.syncState()
        XCTAssertGreaterThan(service.trackElapsed, 12)
        service.seek(to: 10)  // the finished player can't go back by itself
        try await wait { service.isPlaying && service.trackElapsed > 10 && !service.hasPlayerEnded }
        XCTAssertEqual(service.currentTrack?.id, "a")
        XCTAssertLessThan(service.trackElapsed, 12.5)
        try await wait(8, "for the player to end") { service.hasPlayerEnded }
        service.pause()
        try await assertSilent(for: 2)
        XCTAssertEqual(service.currentTrack?.id, "a")
        service.resume()
        try await wait(8) { service.currentTrack?.id == "b" && service.isPlaying }
        service.seek(to: 11)
        try await wait(8, "for the player to end") { service.hasPlayerEnded }
        service.playPreviousInQueue()
        XCTAssertEqual(VLCAudioCallbackBridge.bufferedFrames, 0, "cut off")
        try await waitForSound()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(service.currentTrack?.id, "a", "the old end doesn't skip the new track")
    }

    // MARK: End of item

    /// AC10, S7.
    func testEndOfTrackPausesAtTheEndAndOpensNothing() async throws {
        for mode in [RepeatMode.off, .one] {
            service.applyQueuePreferences(repeatMode: mode, shuffleEnabled: false)
            try await playTracks()
            service.seek(to: 10)
            service.sleepTimer.choose(.endOfTrack)
            service.moveQueueItem(from: 0, to: 1)
            XCTAssertEqual(timer, .endOfTrack, "reordering keeps it")
            try await waitForSound()
            let requests = trackRequests
            try await waitForFire(12)
            XCTAssertGreaterThan(speaker.seconds, 3.3, "heard to the end")
            XCTAssertEqual(service.trackElapsed, length, accuracy: 0.3)
            try await assertSilent(for: 0.5)
            service.pause()
            XCTAssertEqual(service.trackElapsed, length, accuracy: 0.3)
            XCTAssertEqual(trackRequests, requests)
            XCTAssertEqual(service.currentTrack?.id, "a")
            XCTAssertTrue(service.hasActivePlayback)
            service.resume()
            if mode == .one {
                try await waitForSound()
                XCTAssertEqual(service.currentTrack?.id, "a")
                XCTAssertLessThan(service.trackElapsed, 5)
            } else {
                // Moved behind B, so A was the last: nothing is left.
                XCTAssertFalse(service.hasActivePlayback)
            }
            service.stopFromUser()
        }
    }

    func testPlayAfterEndOfTrackGoesOnToTheNextTrack() async throws {
        try await playTracks()
        service.seek(to: 10)
        service.sleepTimer.choose(.endOfTrack)
        try await waitForFire(12)
        try await assertSilent(for: 0.5)
        service.resume()
        XCTAssertEqual(service.currentTrack?.id, "b")
        try await waitForSound()
    }

    /// The player is done about a second before the listener is.
    func testTurningItOffInTheLastSecondGoesOnAsUsual() async throws {
        try await playTracks()
        service.seek(to: 10)
        service.sleepTimer.choose(.endOfTrack)
        try await waitForSound()
        try await wait(8, "for the player to end") { service.hasPlayerEnded }
        XCTAssertGreaterThan(VLCAudioCallbackBridge.bufferedFrames, 4800)
        XCTAssertEqual(timer, .endOfTrack)
        service.sleepTimer.choose(.off)
        try await wait { service.currentTrack?.id == "b" && service.isPlaying }
    }

    /// Also what a seek while paused does without a timer.
    func testSeekingWhilePausedPlaysFromThere() async throws {
        try await playTracks()
        service.pause()
        service.seek(to: 6)
        XCTAssertEqual(service.trackElapsed, 6, accuracy: 0.05)
        service.pause()
        XCTAssertEqual(service.trackElapsed, 6, accuracy: 0.05)
        service.resume()
        try await wait { service.isPlaying && service.trackElapsed > 6 }
        service.seek(to: 10)
        service.sleepTimer.choose(.endOfTrack)
        try await waitForFire(12)
        try await assertSilent(for: 0.5)
        service.seek(to: 3)
        service.resume()
        XCTAssertEqual(service.currentTrack?.id, "a")
        try await wait { service.isPlaying && service.trackElapsed > 3 }
        XCTAssertLessThan(service.trackElapsed, 6)
    }

    /// AC7, AC8.
    func testEndOfChapterInTheMiddleOfAFile() async throws {
        try await playBook([7, 12, length])
        XCTAssertEqual(service.endOfItemSleepOption?.timer, .endOfChapter(end: 7))
        service.sleepTimer.choose(.endOfChapter(end: 7))
        service.seekAudiobook(toGlobal: 10)
        XCTAssertEqual(timer, .endOfChapter(end: 12))
        try await waitForSound()
        try await waitForFire()
        XCTAssertLessThan(speaker.seconds, 5)
        XCTAssertEqual(service.audiobookGlobalTime, 12)
        XCTAssertEqual(service.audiobookCurrentGlobalTime, 12)
        XCTAssertEqual(service.currentChapter?.title, "Chapter 3")
        try await assertSilent(for: 0.5)
        service.resume()
        // Play opens the file again at 12. Until syncState, on the main thread, has
        // told libVLC to go there, it plays from the file's start. On a slow runner
        // that may still be so after 400 ms, and then the hang below is heard at 0 s,
        // not at 12 (beads_mobilemusic-qmpu). Counted from the seek.
        try await wait(8, "for the seek to 12") { service.pendingAudiobookSeekMs == nil }
        speaker.clear()
        // The main thread hangs, as on CI. There the 2 s left in a book of one file were over by the next look.
        Thread.sleep(forTimeInterval: 2.5)
        try await wait { service.isPlaying && service.audiobookGlobalTime > 12.2 }
        try await waitForPlace(from: 12, accuracy: 2)
    }

    func testEndOfChapterAtTheEndOfAFile() async throws {
        try await playBook([length, length * 2], at: 11)
        service.sleepTimer.choose(.endOfChapter(end: length))
        try await waitForFire()
        XCTAssertEqual(service.audiobookGlobalTime, length, accuracy: 0.001)
        XCTAssertEqual(service.audiobookSession?.currentFile.index, 0, "the next file isn't opened")
        try await assertSilent(for: 0.5)
        service.resume()
        try await waitForSound()
        XCTAssertEqual(service.audiobookSession?.currentFile.index, 1)
    }

    /// AC2, S5.
    func testOptionsFollowTheContent() async throws {
        XCTAssertNil(service.endOfItemSleepOption)
        try await playRadio()
        XCTAssertNil(service.endOfItemSleepOption)
        try await playTracks()
        XCTAssertEqual(service.endOfItemSleepOption?.label, "End of track")
        try await playBook([])
        XCTAssertNil(service.endOfItemSleepOption)
        try await playBook([3, 12], gapBefore: 4, files: 1)
        service.sleepTimer.choose(.endOfChapter(end: 3))
        service.seekAudiobook(toGlobal: 5)
        XCTAssertEqual(timer, .off)
        XCTAssertEqual(service.toast, "Sleep timer turned off")
        try await wait { service.endOfItemSleepOption?.timer == nil }
        XCTAssertEqual(service.endOfItemSleepOption?.label, "End of chapter")
    }

    /// AC9, AC11, S8.
    func testEndOfEpisode() async throws {
        let context = PodcastPlaybackContext(libraryItemId: "sleep-test", showTitle: "Show", episodes: [])
        try await playBook([], kind: .podcast(episodeId: "b", context: context), files: 1, at: 10)
        XCTAssertEqual(service.endOfItemSleepOption?.timer, .endOfEpisode)
        service.sleepTimer.choose(.endOfEpisode)
        try await waitForFire()
        XCTAssertNotNil(service.audiobookSession)
        XCTAssertEqual(service.audiobookCurrentGlobalTime, length, accuracy: 0.001)
        service.resume()
        try await wait { service.audiobookSession == nil }

        try await playBook([], kind: .podcast(episodeId: "b", context: context), files: 1)
        service.sleepTimer.choose(.endOfEpisode)
        // Every toast shown, as each hides itself after 3 s: the radio may take
        // longer than that to be heard.
        var toasts: [String] = []
        let shown = service.$toast.compactMap { $0 }.sink { toasts.append($0) }
        defer { shown.cancel() }
        try await playRadio()
        XCTAssertEqual(timer, .off)
        XCTAssertEqual(toasts, ["Playback will pause at the end of this episode", "Sleep timer turned off"])
    }

    /// libVLC is "ended" for a moment only, then "stopped". A busy main thread
    /// must not miss the end, with the timer or without it.
    func testEndOfEpisodeBehindABusyMainThread() async throws {
        let context = PodcastPlaybackContext(libraryItemId: "sleep-test", showTitle: "Show", episodes: [])
        try await playBook([], kind: .podcast(episodeId: "b", context: context), files: 1, at: 10)
        service.sleepTimer.choose(.endOfEpisode)
        try await blockMainThreadOverTheEnd()
        try await waitForFire()
        XCTAssertEqual(service.audiobookCurrentGlobalTime, length, accuracy: 0.001)
    }

    func testNextTrackFollowsABusyMainThread() async throws {
        try await playTracks()
        service.seek(to: 10)
        try await blockMainThreadOverTheEnd()
        try await wait { service.currentTrack?.id == "b" }
    }

    /// The player is done about a second before its 14 s have been heard.
    private func blockMainThreadOverTheEnd() async throws {
        try await wait { service.mediaPlayer.time.intValue > 11_000 }
        Thread.sleep(forTimeInterval: 2.5)
    }

    // MARK: The saved place of a book

    /// Until the book plays from its place, the player reports the file's start.
    func testChoosingOrFiringWhileABookOpens() async throws {
        let context = PodcastPlaybackContext(libraryItemId: "sleep-test", showTitle: "Show", episodes: [])
        try openBook([3, 12, length], files: 1, at: 10)
        service.tickAudiobook()
        XCTAssertEqual(service.endOfItemSleepOption?.timer, .endOfChapter(end: 12))
        XCTAssertEqual(service.currentChapter?.title, "Chapter 2")
        service.sleepTimer.choose(.endOfChapter(end: 12))
        speaker.clear()
        try await waitForFire()
        XCTAssertGreaterThan(speaker.seconds, 1)
        XCTAssertEqual(service.audiobookGlobalTime, 12)

        for kind in [AudiobookSessionKind.book, .podcast(episodeId: "b", context: context)] {
            try openBook([], kind: kind, files: 1, at: 10)
            service.sleepTimer.choose(.minutes(5))
            service.tickAudiobook()
            service.sleepPause(.minutes(5))
            XCTAssertEqual(service.audiobookGlobalTime, 10, accuracy: 0.01)
            XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, 10, accuracy: 0.01)
        }
    }

    /// Whatever happens before the place is reached, it's the place that is kept.
    func testNothingSavesTheStartOfTheFileWhileABookOpens() async throws {
        for way in ["pause", "call", "sync", "background", "stop", "radio", "suspension"] {
            service.stopFromUser()
            service.retirePlayer()
            try openBook([], at: length + 10, path: "/slow", sessionID: way)
            let session = try XCTUnwrap(service.audiobookSession)
            try await wait(3, way) { service.isActiveSession }
            service.syncState()
            var lowest = service.audiobookGlobalTime
            let published = service.$audiobookGlobalTime.sink { [unowned self] in
                if service.audiobookSession === session { lowest = min(lowest, $0) }
            }
            defer { published.cancel() }
            service.lastTeardownTime = .distantPast
            switch way {
            case "pause": service.pause()
            case "call": try await post(.began)
            case "background": service.setBackgroundMode(true)
            case "stop": service.stopFromUser()
            case "radio": service.play(channel: Channel(id: "next", name: "Next", streamURL: server.url("/live")))
            case "suspension": service.pendingAudiobookSeekDeadline = .distantPast  // it went by while asleep
            default: break
            }
            service.syncState()
            if service.audiobookSession != nil { service.syncAudiobookProgress(force: true) }
            XCTAssertEqual(session.lastSyncedGlobalTime, length + 10, accuracy: 0.1, way)
            switch way {
            case "pause": service.resume()
            case "call": try await post(.ended, shouldResume: true)
            case "background": service.setBackgroundMode(false)
            case "stop", "radio": continue
            default: break
            }
            try await wait(8, way) { service.isPlaying && service.audiobookGlobalTime > length + 10.5 }
            XCTAssertGreaterThan(lowest, length + 9.5, way)
        }
    }

    /// The whole way from Play, over a book that is on: its player is still there.
    func testOpeningABookOverAnother() async throws {
        try await playBook([], at: 2)
        let api = try XCTUnwrap(service.audiobookSession?.api)
        let book = Audiobook(id: "other", libraryItemId: "other", libraryId: "L", title: "Other", updatedAt: 0)
        service.playAudiobook(book, via: api, startGlobalTime: 20)
        try await wait { service.audiobookSession?.book.id == "other" }
        var lowest = service.audiobookGlobalTime
        let published = service.$audiobookGlobalTime.sink { lowest = min(lowest, $0) }
        defer { published.cancel() }
        service.tickAudiobook()
        service.syncAudiobookProgress(force: true)
        XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, 20, accuracy: 0.1)
        try await wait { service.isPlaying && service.audiobookGlobalTime > 20.5 }
        XCTAssertGreaterThan(lowest, 19.5)
    }

    /// parity-1yf: a lock screen scrub is book-global, as the in-app seek. Past the end of
    /// the first file it opens the second there, and the place is saved.
    func testARemoteScrubOpensTheRightFileAndSavesThePlace() async throws {
        let item = "scrub-\(UUID().uuidString)"
        try openBook([], files: 2, at: 2, item: item)
        let session = try XCTUnwrap(service.audiobookSession)
        try await waitForSound()
        XCTAssertEqual(session.currentFile.index, 0)
        service.seekFromRemoteCommand(toSeconds: length + 5)
        XCTAssertEqual(session.currentFile.index, 1)
        XCTAssertEqual(service.audiobookGlobalTime, length + 5, accuracy: 0.01)
        XCTAssertEqual(session.lastSyncedGlobalTime, length + 5, accuracy: 0.01)
        let api = session.api
        var queued: Double?
        for _ in 0..<40 where queued == nil {
            queued = await ABSProgressSyncQueue.shared.pendingPosition(forBook: item, via: api)
            if queued == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        XCTAssertEqual(queued ?? 0, length + 5, accuracy: 0.01, "the place is saved")
        try await wait { service.isPlaying && service.audiobookGlobalTime > length + 5.3 }
        XCTAssertLessThan(service.audiobookGlobalTime, length + 8, "plays on from the scrubbed place")
    }

    /// beads_mobilemusic-h9wk: paused, a seek into another file waits there, as one within the file,
    /// and so does one while the sleep timer holds it. Only Play starts it, at the new place.
    func testAPausedSeekIntoAnotherFileStaysPaused() async throws {
        try await playBook([], at: 2)
        let session = try XCTUnwrap(service.audiobookSession)
        for (bySleepTimer, target) in [(false, length + 5), (true, 3)] {
            if bySleepTimer {
                countDown(1)
                try await waitForFire()
            } else {
                service.pause()
            }
            service.seekAudiobook(toGlobal: target)
            XCTAssertFalse(service.buttonPauses)
            XCTAssertEqual(service.audiobookGlobalTime, target, accuracy: 0.01)
            XCTAssertEqual(session.lastSyncedGlobalTime, target, accuracy: 0.01, "the place is saved")
            let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
            XCTAssertEqual(info?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? 0, target, accuracy: 0.01)
            XCTAssertEqual(info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
            try await assertSilent(for: 1, "it stays paused")
            XCTAssertFalse(service.buttonPauses)
            service.resume()
            try await wait { service.isPlaying && service.audiobookGlobalTime > target + 0.3 }
            XCTAssertEqual(session.currentFile.index, target > length ? 1 : 0)
            XCTAssertLessThan(service.audiobookGlobalTime, target + 3, "plays on from the new place")
        }
    }

    /// The same after later seeks, and while the next file opens.
    func testNothingSavesAnotherPlaceWhileMoving() async throws {
        try openBook([], files: 3, at: 2, path: "/slow")
        let session = try XCTUnwrap(service.audiobookSession)
        try await waitForSound()
        service.seekAudiobook(toGlobal: 9)
        service.tickAudiobook()
        XCTAssertEqual(session.lastSyncedGlobalTime, 9, accuracy: 0.01)
        XCTAssertEqual(service.audiobookGlobalTime, 9, accuracy: 0.01)
        service.seekAudiobook(toGlobal: length + 8)
        XCTAssertEqual(session.lastSyncedGlobalTime, length + 8, accuracy: 0.01)
        service.tickAudiobook()
        XCTAssertEqual(service.audiobookGlobalTime, length + 8, accuracy: 0.01)
        service.pause()
        XCTAssertEqual(service.audiobookGlobalTime, length + 8, accuracy: 0.01)
        XCTAssertEqual(session.lastSyncedGlobalTime, length + 8, accuracy: 0.01)
        service.resume()
        try await wait { service.isPlaying && service.audiobookGlobalTime > length + 8.5 }

        service.audiobookFileEnded()
        service.tickAudiobook()
        service.pause()
        XCTAssertEqual(service.audiobookGlobalTime, length * 2, accuracy: 0.01)
        XCTAssertEqual(session.lastSyncedGlobalTime, length * 2, accuracy: 0.01)
    }

    /// The saved place can't be reached: what is heard is the truth.
    func testAFailedSeekReportsWhatIsHeard() async throws {
        try openBook([], files: 1, at: 13)
        service.pendingAudiobookSeekMs = nil  // sent, and nothing came of it
        speaker.clear()
        try await wait(10, "for the true position") { service.audiobookGlobalTime < 12 }
        XCTAssertGreaterThan(speaker.seconds, 2)
        try await waitForPlace(from: 0, accuracy: 1.5)
        service.pause()
        XCTAssertLessThan(service.audiobookSession?.lastSyncedGlobalTime ?? 99, 12)
    }

    /// VLCKit's time is only as new as the main thread. Behind one that hung it
    /// is still the place before the seek, or 0, however much was heard since.
    func testAnOldTimeIsNeverThePlace() async throws {
        func hang(line: UInt = #line) {
            let heard = service.soundHeard, start = Date()
            while service.soundHeard < heard + 3.2, Date().timeIntervalSince(start) < 60 { usleep(10_000) }
            XCTAssertGreaterThan(service.soundHeard, heard + 3.2, line: line)
        }
        try await playBook([], files: 1, at: 2)
        service.seekAudiobook(toGlobal: 8)
        hang()
        service.syncState()
        service.syncAudiobookProgress(force: true)
        XCTAssertGreaterThan(service.audiobookGlobalTime, 7.5)
        XCTAssertGreaterThan(service.audiobookSession?.lastSyncedGlobalTime ?? 0, 7.5)

        service.stopFromUser()
        try openBook([], files: 1, at: 13)
        service.pendingAudiobookSeekMs = nil  // sent, and nothing came of it
        hang()
        service.syncState()
        service.syncAudiobookProgress(force: true)
        XCTAssertGreaterThan(service.audiobookGlobalTime, 2)
        XCTAssertGreaterThan(service.audiobookSession?.lastSyncedGlobalTime ?? 0, 2)
        try await wait(8, "for the true position") { service.audiobookGlobalTime < 12 }
        XCTAssertGreaterThan(service.audiobookGlobalTime, 2)
    }

    /// The main thread hangs after the end has been seen, before the last sound
    /// has come out.
    func testEndOfEpisodeWhenTheMainThreadHangsAfterTheEnd() async throws {
        let context = PodcastPlaybackContext(libraryItemId: "sleep-test", showTitle: "Show", episodes: [])
        try await playBook([], kind: .podcast(episodeId: "b", context: context), files: 1, at: 10)
        service.sleepTimer.choose(.endOfEpisode)
        try await wait { service.hasPlayerEnded }
        DispatchQueue.main.async { Thread.sleep(forTimeInterval: 9) }  // longer than waitForFire() waits
        try await waitForFire()
        XCTAssertEqual(service.audiobookCurrentGlobalTime, length, accuracy: 0.001)
    }

    func testAnEndFarBehindIsNeverThePlace() async throws {
        try await playBook([2, length], files: 1, at: 10)
        service.sleepPause(.endOfChapter(end: 2))
        XCTAssertGreaterThan(service.audiobookGlobalTime, 9.5)
        XCTAssertGreaterThan(service.audiobookSession?.lastSyncedGlobalTime ?? 0, 9.5)
    }

    /// The sync at the fire finds the session expired and opens another.
    func testAFreshSessionDoesNotSkipAFile() async throws {
        try openBook([length, length * 2, length * 3], files: 3, at: 12, path: "/file", sessionID: "expired")
        try await waitForSound()
        service.sleepTimer.choose(.endOfChapter(end: length))
        try await waitForFire()
        try await wait(4, "for the fresh session") { service.audiobookSession?.sessionID == "fresh" }
        XCTAssertEqual(server.requests.map(\.path).filter { $0.hasSuffix("/play") }.count, 1)
        service.resume()
        try await waitForSound()
        XCTAssertEqual(service.audiobookSession?.currentFile.index, 1)
        XCTAssertLessThan(service.audiobookGlobalTime, length * 2)
    }

    /// A station ending by itself has nothing that would follow.
    func testRadioIsNeverHeldAtAnEnd() async throws {
        try await playRadio()
        countDown(0.01)
        XCTAssertFalse(service.sleepTimerTakesEndOfItem())
        XCTAssertNil(service.sleepHold)
    }

    /// Looked up and opened over the network, after the episode has ended.
    func testThePauseWinsOverTheNextEpisode() async throws {
        for item in ["item", "slow"] {  // paused in the lookup, or while it opens
            let next = ABSEpisodeDTO(id: "next-\(item)", title: "Next", duration: length, pubDate: "Tue, 02 Jan 2024 00:00:00 +0000")
            let this = ABSEpisodeDTO(id: "b", title: "This", duration: length, pubDate: "Mon, 01 Jan 2024 00:00:00 +0000")
            let context = PodcastPlaybackContext(libraryItemId: item, showTitle: "Show", episodes: [this, next])
            try await playPodcast(context)
            service.audiobookFileEnded()
            if item == "slow" {
                try await wait { server.requests.contains { $0.path.contains("/play") } }
            }
            service.pause()
            try await assertSilent(for: 1.5, item)
            XCTAssertEqual(service.audiobookSession?.book.id, "b", item)
        }
    }

    /// The listener's choice, paused while it opens. Android's `held`.
    private func pauseWhileAChoiceOpens() async throws -> AudiobookSession {
        try await playBook([], at: 2, path: "/file")
        let old = try XCTUnwrap(service.audiobookSession)
        let opens = choiceOpens, closes = server.requests.filter { $0.path.contains("/fresh/close") }.count
        holdsWaiting.withLock { $0 = true }
        service.playAudiobook(Audiobook(id: "waiting", libraryItemId: "waiting", libraryId: "L", title: "Chosen", updatedAt: 0), via: old.api)
        try await wait { choiceOpens > opens }
        service.pause()
        holdsWaiting.withLock { $0 = false }
        try await wait(5, "for the unused session to close") { server.requests.filter { $0.path.contains("/fresh/close") }.count > closes }
        return old
    }

    private var choiceOpens: Int { server.requests.filter { $0.path.contains("/waiting/play") }.count }

    /// It waits for Play, which opens it, not the paused item, as on Android
    /// (beads_mobilemusic-vlda). Neither place changes meanwhile.
    func testAChoicePausedWhileItOpensOpensOnPlay() async throws {
        let old = try await pauseWhileAChoiceOpens()
        let place = old.lastSyncedGlobalTime
        try await assertSilent(for: 1)
        XCTAssertTrue(service.audiobookSession === old)
        XCTAssertEqual(service.audiobookGlobalTime, place, accuracy: 0.01)
        XCTAssertFalse(server.requests.contains { $0.path.contains("/fresh/sync") }, "no place for what didn't open")
        service.resume()
        try await wait(5, "for the choice") { service.audiobookSession?.book.id == "waiting" && service.isPlaying }
        XCTAssertEqual(choiceOpens, 2, "opened again")
        XCTAssertEqual(old.lastSyncedGlobalTime, place, accuracy: 0.01, "the paused item's place stays")
    }

    /// Held for 5 minutes from the choice, and not for an account that is gone: Play then goes on with the paused item.
    func testAHeldChoiceExpiresOrGoesWithItsAccount() async throws {
        for way in ["expired", "account removed"] {
            service.stopFromUser()
            let old = try await pauseWhileAChoiceOpens()
            let place = old.lastSyncedGlobalTime
            let opens = choiceOpens
            if way == "expired" {
                service.heldChoice?.heldUntil = Date().addingTimeInterval(-1)
            } else {
                service.accountExists = { $0 != "pid" }
            }
            defer { service.accountExists = { _ in true } }
            service.resume()
            try await waitForSound()
            XCTAssertTrue(service.audiobookSession === old, way)
            XCTAssertGreaterThanOrEqual(service.audiobookGlobalTime, place, way)
            XCTAssertEqual(choiceOpens, opens, way)
            XCTAssertNil(service.heldChoice, way)
        }
    }

    /// Only the listener's Play opens it: not a call's end. A call is not the listener's pause, so it holds nothing, as on Android.
    func testAnInterruptionNeverStartsAHeldChoice() async throws {
        _ = try await pauseWhileAChoiceOpens()
        let opens = choiceOpens
        try await post(.began)
        try await post(.ended, shouldResume: true)
        try await assertSilent(for: 1.5)
        XCTAssertEqual(choiceOpens, opens)
        XCTAssertNotNil(service.heldChoice)

        service.stopFromUser()
        try await playBook([], at: 2, path: "/file")
        holdsWaiting.withLock { $0 = true }
        defer { holdsWaiting.withLock { $0 = false } }
        service.playAudiobook(Audiobook(id: "waiting", libraryItemId: "waiting", libraryId: "L", title: "Chosen", updatedAt: 0), via: try XCTUnwrap(service.audiobookSession?.api))
        try await wait { choiceOpens > opens }
        try await post(.began)
        XCTAssertNil(service.heldChoice)
    }

    /// A call comes while the listener's choice opens: it still opens, waits, and starts after the call instead of the
    /// book or station the call interrupted, as on Android (beads_mobilemusic-viaz). The call's end starts it, as Android's does,
    /// whether or not iOS says to resume. The interrupted book's place stays.
    func testACallWhileAChoiceOpensStartsItAfterTheCall() async throws {
        let auth = AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: "pid",
                                      loadTokens: { _ in .init(accessToken: "t", refreshToken: "t") }, saveTokens: { _, _ in }, clearTokens: { _ in })
        try await post(.ended)  // a stray one, as on CI after other suites: the counts of each never match again
        // A song rides the call out, and with nothing playing nothing pauses: the open goes on by itself there.
        for (interrupted, shouldResume) in [("book", true), ("book", false), ("station", true), ("song", true), ("nothing", true)] {
            let label = "\(interrupted), shouldResume \(shouldResume)"
            service.stopFromUser()
            switch interrupted {
            case "book": try await playBook([], at: 2, path: "/file")
            case "station": try await playRadio()
            case "song": try await playTracks()
            default: break
            }
            let old = service.audiobookSession
            holdsWaiting.withLock { $0 = true }
            defer { holdsWaiting.withLock { $0 = false } }
            let opens = choiceOpens
            service.playAudiobook(Audiobook(id: "waiting", libraryItemId: "waiting", libraryId: "L", title: "Chosen", updatedAt: 0),
                                  via: old?.api ?? AudiobookshelfAPI(host: host, auth: auth))
            try await wait { choiceOpens > opens }
            service.sessionAvailableOverride = false  // the call
            try await post(.began)
            let place = old?.lastSyncedGlobalTime
            holdsWaiting.withLock { $0 = false }
            // Held, not just opened: a song that rides the call out goes on until the choice's file replaces it.
            try await wait(5, "for the choice, \(label)") {
                service.audiobookSession?.book.id == "waiting" && service.audiobookSession?.phase == .ready && !service.isBuffering
            }
            XCTAssertTrue(service.startsAfterCall, label)
            XCTAssertNil(service.interruptedSource, "what the call interrupted doesn't come back, \(label)")
            try await assertSilent(for: 1, label)
            service.sessionAvailableOverride = nil
            try await post(.ended, shouldResume: shouldResume)
            try await wait(5, "for the choice to play, \(label)") { service.isPlaying && service.audiobookSession?.book.id == "waiting" }
            XCTAssertNil(service.currentChannel, label)
            if let old, let place { XCTAssertEqual(old.lastSyncedGlobalTime, place, accuracy: 0.01, "the interrupted book's place stays") }
        }
    }

    /// Play during a call opens the choice a pause held, which starts after the call, as Android's `listenerPlays`.
    /// One whose hold is over, or whose account is gone, opens nothing, and nothing starts after the call.
    func testPlayDuringACallOpensAHeldChoiceAfterIt() async throws {
        for way in ["held", "expired", "account removed"] {
            service.stopFromUser()
            let old = try await pauseWhileAChoiceOpens()
            let place = old.lastSyncedGlobalTime
            let opens = choiceOpens
            if way == "expired" { service.heldChoice?.heldUntil = Date().addingTimeInterval(-1) }
            if way == "account removed" { service.accountExists = { $0 != "pid" } }
            defer { service.accountExists = { _ in true } }
            service.sessionAvailableOverride = false  // the call
            try await post(.began)
            service.resume()
            XCTAssertNil(service.heldChoice, way)
            if way == "held" {
                try await wait(5, "for the choice") { service.audiobookSession?.book.id == "waiting" }
                XCTAssertEqual(choiceOpens, opens + 1)
                XCTAssertTrue(service.startsAfterCall)
            }
            try await assertSilent(for: 1, way)
            service.sessionAvailableOverride = nil
            try await post(.ended, shouldResume: true)
            if way == "held" {
                try await wait(5, "for the choice to play") { service.isPlaying }
            } else {
                try await assertSilent(for: 1.5, way)
                XCTAssertTrue(service.audiobookSession === old, way)
                XCTAssertEqual(choiceOpens, opens, way)
            }
            XCTAssertEqual(old.lastSyncedGlobalTime, place, accuracy: 0.01, way)
        }
    }

    /// The headphones go while the next episode is looked up or opened: it doesn't start on the speaker,
    /// and nothing that plays goes on there either (beads_mobilemusic-oe4u).
    func testUnpluggingPausesWhatWouldStart() async throws {
        service.onSpeakerOverride = true
        defer { service.onSpeakerOverride = nil }
        func unplug() {
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        }
        for item in ["item", "slow"] {
            let next = ABSEpisodeDTO(id: "next-\(item)", title: "Next", duration: length, pubDate: "Tue, 02 Jan 2024 00:00:00 +0000")
            let this = ABSEpisodeDTO(id: "b", title: "This", duration: length, pubDate: "Mon, 01 Jan 2024 00:00:00 +0000")
            let context = PodcastPlaybackContext(libraryItemId: item, showTitle: "Show", episodes: [this, next])
            try await playPodcast(context)
            service.audiobookFileEnded()
            if item == "slow" {
                try await wait { server.requests.contains { $0.path.contains("/play") } }
            }
            XCTAssertTrue(service.isPlaying || service.isBuffering, "plays or opens: \(item)")
            unplug()
            // The output is held from the unplug until its pause has run (beads_mobilemusic-v6u1).
            // Counted from when the hold is on: "b" may still play until then (beads_mobilemusic-134b).
            speaker.clear()
            try await wait { !service.isPlaying && !service.isBuffering }
            XCTAssertEqual(speaker.seconds, 0, "nothing is heard before the pause: \(item)")
            try await assertSilent(for: 1.5, item)
            XCTAssertEqual(service.audiobookSession?.book.id, "b", item)
        }
        service.stopFromUser()
        try await playTracks()
        unplug()
        try await wait { !service.isPlaying }
        try await assertSilent(for: 1.5, "music")
    }

    /// What starts after the unplug is told but before its pause gets the main actor isn't heard on the
    /// speaker either, and the place stays (beads_mobilemusic-v6u1).
    func testAStartBeforeTheUnplugsPauseIsNotHeard() async throws {
        service.onSpeakerOverride = true
        defer { service.onSpeakerOverride = nil }
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), userInfo: [
            AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        try openBook([], at: 0)  // a local file: it starts on this turn, ahead of the pause
        Thread.sleep(forTimeInterval: 1)  // the main actor is busy, the player and the speaker aren't
        try await wait { !service.isPlaying && !service.isBuffering }
        XCTAssertEqual(speaker.seconds, 0, "nothing is heard before the pause")
        try await assertSilent(for: 1, "after the pause")
        XCTAssertEqual(service.audiobookGlobalTime, 0, accuracy: 0.05, "the place stays")
    }

    /// The headphones go during a call: its end resumes nothing, music or book (beads_mobilemusic-oe4u).
    func testUnpluggingDuringACallResumesNothingAfterIt() async throws {
        service.onSpeakerOverride = true  // the phone
        defer { service.onSpeakerOverride = nil }
        for kind in ["track", "book"] {
            service.stopFromUser()
            if kind == "track" { try await playTracks() } else { try await playBook([], at: 2) }
            try await post(.began)
            XCTAssertNotNil(service.interruptedSource, kind)
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            try await wait(2, "for the unplug, \(kind)") { service.interruptedSource == nil }
            try await post(.ended, shouldResume: true)
            try await assertSilent(for: 1.5, kind)
            XCTAssertFalse(service.isActiveSession, kind)
        }
    }

    /// A Bluetooth handoff, or a call's profile swap, doesn't end on the speaker: it plays on (beads_mobilemusic-oe4u).
    func testAHandoffToAnotherDeviceDoesNotPause() async throws {
        service.onSpeakerOverride = false
        defer { service.onSpeakerOverride = nil }
        try await playTracks()
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), userInfo: [
            AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        try await Task.sleep(nanoseconds: 500_000_000)
        speaker.clear()
        try await wait(3, "for more sound") { speaker.seconds > 0.3 }
        XCTAssertTrue(service.isActiveSession)
    }

    /// "b" at 11.5 of 14 s, with one episode after it.
    private func playLastSeconds(ofEpisodeIn item: String) async throws {
        let next = ABSEpisodeDTO(id: "next", title: "Next", duration: length, pubDate: "Tue, 02 Jan 2024 00:00:00 +0000")
        let this = ABSEpisodeDTO(id: "b", title: "This", duration: length, pubDate: "Mon, 01 Jan 2024 00:00:00 +0000")
        let context = PodcastPlaybackContext(libraryItemId: item, showTitle: "Show", episodes: [this, next])
        try openBook([], kind: .podcast(episodeId: "b", context: context), files: 1, at: 11.5, path: "/file", item: item)
        try await waitForSound()
    }

    /// No signal when an episode, or a file of a book, ends.
    func testWhatFollowsCannotBeOpened() async throws {
        for isBook in [false, true] {
            // After 5 minutes of tries the network no longer opens the next episode.
            for way in isBook ? ["play", "network", "pause", "call"] : ["play", "pause", "call"] {
                let what = "\(isBook ? "book" : "episode"), \(way)"
                let followed = { [unowned self] in
                    isBook ? service.audiobookSession?.currentFile.index == 1 : service.audiobookSession?.book.id == "next"
                }
                service.stopFromUser()
                service.error = nil
                service.otherAudioPlayingOverride = false
                if isBook {
                    try openBook([], at: 11.5, path: "/file")
                    try await waitForSound()
                } else {
                    try await playLastSeconds(ofEpisodeIn: "item")
                }
                noSignal.withLock { $0 = true }
                defer { noSignal.withLock { $0 = false } }
                if !isBook { try await giveUpOnTheNext(what) }
                try await wait(15, "for the error, \(what)") { service.error != nil && !service.isPlaying }
                try await wait(5, "paused, \(what)") { !service.isActiveSession && !service.isBuffering }
                XCTAssertNotNil(service.error, what)
                XCTAssertEqual(service.audiobookGlobalTime, length, accuracy: 0.01, what)
                noSignal.withLock { $0 = false }
                switch way {
                case "play": service.togglePlayPause()
                case "network": service.networkPathMonitor.onTransition?("test")
                case "pause", "call":
                    if way == "pause" { service.pause() } else { service.otherAudioPlayingOverride = true }
                    service.networkPathMonitor.onTransition?("test")
                    try await assertSilent(for: 1.5, what)
                    service.resume()
                default: break
                }
                try await waitForSound()
                XCTAssertTrue(followed(), what)
                XCTAssertNil(service.error, what)
            }
        }
    }

    /// Play then goes on with what follows: the very end can't be reopened.
    func testPausingInTheLastSecondOfAFile() async throws {
        try openBook([], at: 11.5, path: "/file")
        try await waitForSound()
        try await wait(12, "for the player to end") { service.hasPlayerEnded }
        service.pause()
        XCTAssertEqual(service.audiobookGlobalTime, length, accuracy: 0.001)
        try await assertSilent(for: 1)
        service.togglePlayPause()
        try await waitForSound()
        XCTAssertEqual(service.audiobookSession?.currentFile.index, 1)

        service.stopFromUser()
        try await playLastSeconds(ofEpisodeIn: "item")
        try await wait(12, "for the player to end") { service.hasPlayerEnded }
        service.pause()
        XCTAssertEqual(service.audiobookGlobalTime, length, accuracy: 0.001)
        try await assertSilent(for: 1)
        try await Task.sleep(nanoseconds: 500_000_000)
        service.togglePlayPause()
        try await waitForSound()
        XCTAssertEqual(service.audiobookSession?.book.id, "next")
    }

    func testSeekingBackWinsOverTheNextEpisode() async throws {
        try await playLastSeconds(ofEpisodeIn: "slow")
        try await wait(12, "for the next one to open") { server.requests.contains { $0.path.contains("/play") } }
        service.seekAudiobook(toGlobal: 5)
        XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, 5, accuracy: 0.01)
        try await waitForSound()
        try await wait(5, "for the unused session to close") { server.requests.contains { $0.path.hasSuffix("/close") } }
        XCTAssertEqual(service.audiobookSession?.book.id, "b")
        XCTAssertTrue(service.isPlaying)
        try await waitForPlace(from: 5, accuracy: 2)
    }

    /// Chosen in the half second before a song comes back after a call.
    func testABookThatFailsToOpenLeavesNothingWaiting() async throws {
        try await playTracks()
        let auth = AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: "pid",
                                      loadTokens: { _ in .init(accessToken: "t", refreshToken: "t") }, saveTokens: { _, _ in }, clearTokens: { _ in })
        try await post(.began)
        try await wait(6, "for the long-call pause") { !service.isActiveSession }
        try await post(.ended, shouldResume: true)  // the song comes back in half a second
        noSignal.withLock { $0 = true }
        defer { noSignal.withLock { $0 = false } }
        service.playAudiobook(Audiobook(id: "x", libraryItemId: "x", libraryId: "L", title: "X", updatedAt: 0),
                              via: AudiobookshelfAPI(host: host, auth: auth))
        try await wait(8, "for the error") { service.error != nil }
        try await assertSilent(for: 1)
        XCTAssertNil(service.interruptedSource)
        // The song the call paused in place (emso) is still there, paused: nothing starts over it.
        XCTAssertEqual(service.currentTrack?.id, "a")
        let startup = Channel(id: "startup", name: "Startup", streamURL: server.url("/live"))
        XCTAssertFalse(service.playStartupStation(startup, in: [startup]))
        try await assertSilent(for: 1)
    }

    func testPausingWhileABookOpens() async throws {
        try await playBook([], at: 2)
        let api = try XCTUnwrap(service.audiobookSession?.api)
        service.playAudiobook(Audiobook(id: "slow", libraryItemId: "slow", libraryId: "L", title: "Other", updatedAt: 0), via: api)
        try await wait { server.requests.contains { $0.path.contains("/play") } }
        service.pause()
        try await assertSilent(for: 1.5)
        XCTAssertEqual(service.audiobookSession?.book.id, "b")
        try await wait(5, "for the unused session to close") { server.requests.contains { $0.path.contains("/fresh/close") } }
    }

    /// The session of one book expires, and another book is on by the time the new one comes.
    func testALateFreshSessionDoesNotReplaceAnotherBook() async throws {
        try openBook([], path: "/file", sessionID: "expired", item: "slow")
        try await waitForSound()
        service.syncAudiobookProgress(force: true)
        try await wait { server.requests.contains { $0.path.contains("/play") } }
        try openBook([], path: "/file", sessionID: "another")
        try await wait(5, "for the unused session to close") { server.requests.contains { $0.path.contains("/fresh/close") } }
        XCTAssertEqual(service.audiobookSession?.sessionID, "another")
    }

    /// The same book: its next file is on by the time the new session comes.
    func testALateFreshSessionDoesNotGoBackAFile() async throws {
        try openBook([], files: 3, at: 9, path: "/file", sessionID: "expired", item: "slow")
        try await waitForSound()
        service.audiobookFileEnded()
        try await wait(5, "for the fresh session") { service.audiobookSession?.sessionID == "fresh" }
        XCTAssertEqual(service.audiobookSession?.currentFile.index, 1)
        try await waitForSound()
        service.syncAudiobookProgress(force: true)
        XCTAssertGreaterThanOrEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, length)
        XCTAssertLessThan(service.audiobookSession?.lastSyncedGlobalTime ?? 99, length * 2)
    }

    /// The phone is locked: the player is looked at every 10 s.
    func testASeekInTheBackground() async throws {
        try await playBook([8, length], files: 1)
        service.setBackgroundMode(true)
        defer { service.setBackgroundMode(false) }
        service.seekAudiobook(toGlobal: 4)
        speaker.clear()
        try await wait { speaker.seconds > 2 }
        service.pause()
        XCTAssertGreaterThan(service.audiobookSession?.lastSyncedGlobalTime ?? 0, 5)
        XCTAssertGreaterThan(service.audiobookGlobalTime, 5)

        service.resume()
        try await waitForSound()
        service.setBackgroundMode(true)
        service.seekAudiobook(toGlobal: 4)
        service.sleepTimer.choose(.endOfChapter(end: 8))
        speaker.clear()
        try await waitForFire()
        XCTAssertLessThan(speaker.seconds, 6)
    }

    /// Started from the lock screen or in the car, or locked right after. Until
    /// it plays from its place, a look every 10 s would come far too late.
    func testOpeningInTheBackground() async throws {
        defer { service.setBackgroundMode(false) }
        for way in ["book", "song", "locked right after"] {
            service.stopFromUser()
            service.setBackgroundMode(way != "locked right after")
            if way == "song" {
                service.setQueue([makeTrack(id: "a", title: "A")], startIndex: 0, via: NavidromeAPI(host: host, username: "u", password: "p"))
            } else {
                try openBook([], files: 1, at: 5)
            }
            service.setBackgroundMode(true)
            service.syncState()
            XCTAssertTrue(service.isBuffering, way)
            XCTAssertEqual(service.currentPollInterval, service.fastPollInterval, way)
            try await wait(8, "for \(way)") { service.isPlaying && service.pendingAudiobookSeekMs == nil }
            service.syncState()
            XCTAssertEqual(service.currentPollInterval, 10, way)
        }
    }

    func testASeekAtThreeTimesTheSpeed() async throws {
        let rate = AudioPlayerService.playbackRate
        service.setPlaybackRate(3)
        service.setBackgroundMode(true)
        defer {
            service.setPlaybackRate(rate)
            service.setBackgroundMode(false)
        }
        try await playBook([], files: 3)
        service.setBackgroundMode(true)
        service.seekAudiobook(toGlobal: 3)
        speaker.clear()
        try await wait { speaker.seconds > 1.2 }
        service.syncAudiobookProgress(force: true)
        XCTAssertGreaterThan(service.audiobookSession?.lastSyncedGlobalTime ?? 0, 5)
    }

    /// The end comes before the player has been seen at the new place.
    func testSeekingCloseToTheEndOfAnEpisode() async throws {
        let context = PodcastPlaybackContext(libraryItemId: "sleep-test", showTitle: "Show", episodes: [])
        try await playBook([], kind: .podcast(episodeId: "b", context: context), files: 1)
        let session = try XCTUnwrap(service.audiobookSession)
        service.seekAudiobook(toGlobal: 12.8)
        try await wait(12, "for the end") { service.audiobookSession == nil }
        XCTAssertEqual(session.lastSyncedGlobalTime, length, accuracy: 0.01)
    }

    func testFiringWhileAnotherFileOpens() async throws {
        try openBook([], files: 3, path: "/slow")
        try await waitForSound()
        service.seekAudiobook(toGlobal: length + 5)
        service.sleepPause(.minutes(5))
        XCTAssertEqual(service.audiobookGlobalTime, length + 5, accuracy: 0.01)
        XCTAssertEqual(service.sleepHold?.atEnd, false)
        service.resume()
        try await wait { service.isPlaying && service.audiobookGlobalTime > length + 5.5 }
        XCTAssertLessThan(service.audiobookGlobalTime, length + 10)
    }

    /// The place held in one book isn't the place in the next.
    func testAHeldBookAndTheNextOne() async throws {
        try await playBook([], at: 3)
        let api = try XCTUnwrap(service.audiobookSession?.api)
        service.sleepPause(.minutes(5))
        service.nowPlayingArtworkURL = nil
        var synced: Double?
        // Set when the session is there and its player isn't yet.
        let opened = service.$nowPlayingArtworkURL.dropFirst().sink { [unowned self] _ in
            service.syncAudiobookProgress(force: true)
            synced = synced ?? service.audiobookSession?.lastSyncedGlobalTime
        }
        defer { opened.cancel() }
        service.playAudiobook(Audiobook(id: "other", libraryItemId: "other", libraryId: "L", title: "Other", updatedAt: 0), via: api, startGlobalTime: 20)
        try await wait { synced != nil }
        XCTAssertEqual(service.audiobookSession?.book.id, "other")
        XCTAssertEqual(synced ?? 0, 20, accuracy: 0.01)
    }

    func testTheStoppedPlayerIsNotAskedForThePlace() async throws {
        try await playBook([], at: 5)
        service.pause()
        let place = service.audiobookGlobalTime
        XCTAssertGreaterThan(place, 4.5)
        service.setBackgroundMode(true)
        defer { service.setBackgroundMode(false) }
        try await assertSilent(for: 1)
        service.syncAudiobookProgress(force: true)
        XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, place, accuracy: 0.01)
        XCTAssertEqual(service.audiobookCurrentGlobalTime, place, accuracy: 0.01)
    }

    /// Paused, the player's time is never the place, even once the target is let go: the place
    /// saved, the place sent and the place Play goes on from are one (beads_mobilemusic-izn9).
    func testThePausedPlaceIsNotThePlayersLateTime() async throws {
        try await playBook([], at: 5)
        service.pause()
        let place = service.audiobookGlobalTime
        XCTAssertGreaterThan(place, 4.5)
        // A player whose time is another than the place (0), and the target let go, as a late time does.
        service.retirePlayer()
        service.audiobookTarget = nil
        service.syncAudiobookProgress(force: true)
        XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, place, accuracy: 0.01, "sent")
        XCTAssertEqual(service.audiobookCurrentGlobalTime, place, accuracy: 0.01, "saved")
        XCTAssertEqual(service.audiobookGlobalTime, place, accuracy: 0.01, "where Play goes on")
    }

    func testAPauseDuringTheLookupKeepsTheDownload() async throws {
        let settings = SettingsViewModel(audioPlayer: service, providerManager: .shared, settingsFilename: "unused.json", automaticallyLoad: false)
        settings.settings.autoDeleteEpisodeAfterPlayed = true
        let id = AudiobookDownloadRecord.episodeRecordID(showID: "item", episodeID: "b")
        let store = NavidromeStore.shared
        // The playing account's copy ("pid", see openBook): one with no owner is kept (beads_mobilemusic-oi1h).
        try store.upsert(audiobookDownload: AudiobookDownloadRecord(id: id, title: "This", status: .completed, files: [], chapters: [], createdAt: 0, updatedAt: 0, accountID: "pid"))
        defer { try? store.deleteAudiobookDownload(forBook: id, accountID: "pid") }
        try await playLastSeconds(ofEpisodeIn: "item")
        service.audiobookFileEnded()
        service.pause()
        try await assertSilent(for: 1)
        XCTAssertNotNil(try store.audiobookDownload(forBook: id, accountID: "pid"))
        service.resume()
        try await waitForSound()
        XCTAssertEqual(service.audiobookSession?.book.id, "next")
        XCTAssertNil(try store.audiobookDownload(forBook: id, accountID: "pid"))
    }

    /// The signal goes after 21 of 42 s, and what had been received is played.
    func testTheConnectionIsLostInTheMiddleOfAFile() async throws {
        let long = length * 3
        let next = ABSEpisodeDTO(id: "next", title: "Next", duration: length, pubDate: "Tue, 02 Jan 2024 00:00:00 +0000")
        let this = ABSEpisodeDTO(id: "b", title: "This", duration: long, pubDate: "Mon, 01 Jan 2024 00:00:00 +0000")
        let podcast = AudiobookSessionKind.podcast(episodeId: "b", context: PodcastPlaybackContext(libraryItemId: "item", showTitle: "Show", episodes: [this, next]))
        for kind in [podcast, .book] {
            for way in ["play", "network", "pause", "timer"] {
                let what = "\(kind), \(way)"
                service.stopFromUser()
                service.error = nil
                isCutShort.withLock { $0 = true }
                noSignal.withLock { $0 = false }
                try openBook([], kind: kind, at: 17, path: "/long", length: long, item: "item")
                try await waitForSound()
                noSignal.withLock { $0 = true }
                defer { noSignal.withLock { $0 = false } }
                if way == "pause" || way == "timer" {
                    try await wait(12, "for the player to end, \(what)") { service.hasPlayerEnded }
                    if way == "pause" { service.pause() } else { service.sleepPause(.minutes(5)) }
                } else {
                    try await wait(12, "for the error, \(what)") { service.error != nil }
                }
                XCTAssertFalse(service.isActiveSession, what)
                XCTAssertFalse(service.isBuffering, what)
                let place = service.audiobookGlobalTime
                XCTAssertEqual(place, 20, accuracy: 2, what)
                XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, place, accuracy: 0.01, what)
                XCTAssertNotEqual(service.sleepHold?.atEnd, true, what)
                noSignal.withLock { $0 = false }
                isCutShort.withLock { $0 = false }
                if way == "network" { service.networkPathMonitor.onTransition?("test") } else { service.resume() }
                try await waitForSound()
                XCTAssertEqual(service.audiobookSession?.book.id, "b", what)
                XCTAssertEqual(service.audiobookSession?.currentFile.index, 0, what)
                try await wait(12, "for the place, \(what)") { service.audiobookGlobalTime > place + 0.5 }
                XCTAssertLessThan(service.audiobookGlobalTime, place + speaker.seconds + 3, what)
            }
        }
    }

    /// The try to open the next episode that is due, once one is.
    private func dueTry(_ what: String = "", line: UInt = #line) async throws -> @MainActor () -> Void {
        try await wait(15, "for a try to be due, \(what)", line: line) { nextTry != nil }
        if nextTry == nil, let file = await DebugLogger.shared.shareableLogFile(), let log = try? String(contentsOf: file, encoding: .utf8) {
            // beads_mobilemusic-134b: seen only on CI, where the session was replaced instead of tried again.
            print("The player's log before the missing try (\(what)):\n" + log.split(separator: "\n").suffix(80).joined(separator: "\n"))
        }
        defer { nextTry = nil }
        return try XCTUnwrap(nextTry, line: line)
    }

    /// The next episode is tried until 5 minutes have passed.
    private func giveUpOnTheNext(_ what: String = "", line: UInt = #line) async throws {
        let run = try await dueTry(what, line: line)
        service.movingOnSince = service.movingOnSince?.addingTimeInterval(-301)
        run()
    }

    /// The next episode can't be opened: Buffering, and it is tried again after
    /// 2, 4, 8 and then every 15 s, as on Android (beads_mobilemusic-d56f).
    func testTheNextEpisodeIsTriedAgain() async throws {
        try await playLastSeconds(ofEpisodeIn: "item")
        noSignal.withLock { $0 = true }
        defer { noSignal.withLock { $0 = false } }
        for index in 0...5 {
            let run = try await dueTry("\(index)")
            XCTAssertTrue(service.isBuffering, "\(index)")
            XCTAssertTrue(service.buttonPauses, "\(index)")
            XCTAssertNil(service.error, "\(index)")
            XCTAssertEqual(service.audiobookSession?.book.id, "b", "\(index)")
            XCTAssertEqual(service.audiobookGlobalTime, length, accuracy: 0.01, "\(index)")
            XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, length, accuracy: 0.01, "\(index)")
            if index == 5 { noSignal.withLock { $0 = false } }
            run()
        }
        XCTAssertEqual(retryWaits, [2, 4, 8, 15, 15, 15])
        try await waitForSound()
        XCTAssertEqual(service.audiobookSession?.book.id, "next")
        XCTAssertNil(service.error)
    }

    /// Not after 5 minutes, nor once the listener has paused, stopped or chosen
    /// something else, nor after the sleep timer or the headphones are gone.
    func testTheNextEpisodeStartsByItselfOnlyForAWhile() async throws {
        let opens = { [unowned self] in server.requests.filter { $0.path.contains("/play") }.count }
        for way in ["later", "pause", "stop", "station", "timer", "unplugged", "in a call", "after a seek"] {
            service.stopFromUser()
            service.error = nil
            service.lastTeardownTime = .distantPast
            try await playLastSeconds(ofEpisodeIn: "item")
            noSignal.withLock { $0 = true }
            defer { noSignal.withLock { $0 = false } }
            let run = try await dueTry(way)
            noSignal.withLock { $0 = false }
            let opened = opens()
            switch way {
            case "later": service.movingOnSince = service.movingOnSince?.addingTimeInterval(-301)
            case "pause": service.togglePlayPause()
            case "stop": service.stopFromUser()
            case "station": service.play(channel: Channel(id: "live", name: "Live", streamURL: server.url("/live")))
            case "timer": service.sleepPause(.minutes(5))
            case "in a call": service.sessionAvailableOverride = false
            case "after a seek": service.seekAudiobook(toGlobal: 5)
            default:
                NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), userInfo: [
                    AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            run()
            if way == "station" || way == "after a seek" {
                try await waitForSound()
                try await Task.sleep(nanoseconds: 1_500_000_000)
                XCTAssertEqual(service.currentChannel?.id, way == "station" ? "live" : nil, way)
                XCTAssertEqual(service.audiobookSession?.book.id, way == "station" ? nil : "b", way)
                continue
            }
            try await assertSilent(for: 1.5, way)
            XCTAssertFalse(service.isBuffering, way)
            XCTAssertNil(nextTry, way)
            if way == "stop" {
                XCTAssertNil(service.audiobookSession, way)
                continue
            }
            if way != "in a call" {  // which opens it, and holds it there
                XCTAssertEqual(opens(), opened, way)
                XCTAssertEqual(service.audiobookSession?.book.id, "b", way)
                XCTAssertEqual(service.audiobookGlobalTime, length, accuracy: 0.01, way)
            }
            XCTAssertEqual(service.error, way == "later" ? "Couldn't open the next item" : nil, way)
            service.sessionAvailableOverride = nil
            service.resume()
            try await waitForSound()
            XCTAssertEqual(service.audiobookSession?.book.id, "next", way)
        }
        service.movingOnSince = Date()
        service.lastTeardownTime = .distantPast
        service.play(channel: Channel(id: "live", name: "Live", streamURL: server.url("/live")))
        XCTAssertNil(service.movingOnSince)
    }

    /// The listener chooses an episode of the show, or a book.
    private func choose(_ id: String, book: Bool = false) throws {
        let api = try XCTUnwrap(service.audiobookSession?.api)
        if book {
            return service.playAudiobook(Audiobook(id: id, libraryItemId: id, libraryId: "L", title: id, updatedAt: 0), via: api)
        }
        let episode = ABSEpisodeDTO(id: id, title: id, duration: length, pubDate: nil)
        service.playPodcastEpisode(episode, via: api, context: PodcastPlaybackContext(libraryItemId: "item", showTitle: "Show", episodes: [episode]))
    }

    /// What the listener chooses once an episode has ended, and can't be opened,
    /// is tried again as the next episode is, and comes instead of it. Android's
    /// playChosen (beads_mobilemusic-afgv).
    func testAChoiceAtTheEndIsTriedAgain() async throws {
        for isBook in [false, true] {
            let what = isBook ? "book" : "episode"
            service.stopFromUser()
            service.error = nil
            service.lastTeardownTime = .distantPast
            retryWaits = []
            try await playLastSeconds(ofEpisodeIn: "item")
            noSignal.withLock { $0 = true }
            defer { noSignal.withLock { $0 = false } }
            for _ in 0..<2 { try await dueTry(what)() }  // the next episode's tries
            let stale = try await dueTry(what)
            XCTAssertEqual(retryWaits, [2, 4, 8], what)
            retryWaits = []
            try choose("chosen", book: isBook)  // its own tries, from 2 s
            for index in 0...4 {
                let run = try await dueTry("\(what) \(index)")
                XCTAssertTrue(service.isBuffering, "\(what) \(index)")
                XCTAssertNil(service.error, "\(what) \(index)")
                XCTAssertEqual(service.audiobookSession?.book.id, "b", "\(what) \(index)")
                if index == 0 {
                    stale()  // the choice ended it
                    XCTAssertNil(nextTry, what)
                }
                if index == 4 { noSignal.withLock { $0 = false } }
                run()
            }
            XCTAssertEqual(retryWaits, [2, 4, 8, 15, 15], what)
            try await waitForSound()
            XCTAssertEqual(service.audiobookSession?.book.id, "chosen", what)
            XCTAssertNil(service.error, what)
        }
    }

    /// Not after 5 minutes, but then Play opens it; not after Stop or another
    /// choice. A pause ends the tries, and Play opens it too.
    func testAChoiceAtTheEndIsTriedOnlyForAWhile() async throws {
        let opens = { [unowned self] in server.requests.filter { $0.path.contains("/play/chosen") }.count }
        for way in ["later", "pause", "stop", "another"] {
            service.stopFromUser()
            service.error = nil
            service.lastTeardownTime = .distantPast
            try await playLastSeconds(ofEpisodeIn: "item")
            noSignal.withLock { $0 = true }
            defer { noSignal.withLock { $0 = false } }
            _ = try await dueTry(way)  // the next episode's
            try choose("chosen")
            let run = try await dueTry(way)
            noSignal.withLock { $0 = false }
            let opened = opens()
            switch way {
            case "later": service.movingOnSince = service.movingOnSince?.addingTimeInterval(-301)
            case "pause": service.togglePlayPause()
            case "stop": service.stopFromUser()
            default: try choose("other")
            }
            run()
            if way == "another" {
                try await waitForSound()
                try await Task.sleep(nanoseconds: 1_500_000_000)
                XCTAssertEqual(service.audiobookSession?.book.id, "other", way)
                XCTAssertEqual(opens(), opened, way)
                continue
            }
            try await assertSilent(for: 1.5, way)
            XCTAssertEqual(opens(), opened, way)
            XCTAssertNil(nextTry, way)
            XCTAssertFalse(service.isBuffering, way)
            if way == "stop" {
                XCTAssertNil(service.audiobookSession, way)
                continue
            }
            XCTAssertEqual(service.audiobookSession?.book.id, "b", way)
            XCTAssertEqual(service.error, way == "later" ? "Couldn't open the next item" : nil, way)
            service.resume()
            try await waitForSound()
            XCTAssertEqual(service.audiobookSession?.book.id, "chosen", way)
        }
    }

    /// Seeking back into the ended episode: its end then opens the next episode,
    /// not the failed choice, as on Android.
    func testSeekingBackDropsAFailedChoice() async throws {
        try await playLastSeconds(ofEpisodeIn: "item")
        noSignal.withLock { $0 = true }
        defer { noSignal.withLock { $0 = false } }
        _ = try await dueTry()  // the next episode's
        try choose("chosen")
        let run = try await dueTry()
        noSignal.withLock { $0 = false }
        service.seekAudiobook(toGlobal: length - 3)
        run()
        try await waitForSound()
        XCTAssertEqual(service.audiobookSession?.book.id, "b")
        try await wait(15, "for the end") { service.audiobookSession?.book.id != "b" }
        try await waitForSound()
        XCTAssertEqual(service.audiobookSession?.book.id, "next")
    }

    /// A pause while the choice is being opened again: Play opens it, not the
    /// episode after the ended one.
    func testPausingWhileAChoiceIsOpenedAgain() async throws {
        try await playLastSeconds(ofEpisodeIn: "item")
        noSignal.withLock { $0 = true }
        defer { noSignal.withLock { $0 = false } }
        _ = try await dueTry()  // the next episode's
        try choose("slow-chosen")  // half a second to open
        let run = try await dueTry()
        noSignal.withLock { $0 = false }
        let opens = { [unowned self] in server.requests.filter { $0.path.contains("/play/slow-chosen") }.count }
        let opened = opens()
        run()
        try await wait { opens() > opened }
        service.togglePlayPause()
        try await assertSilent(for: 1.5)
        XCTAssertEqual(service.audiobookSession?.book.id, "b")
        service.resume()
        try await waitForSound()
        XCTAssertEqual(service.audiobookSession?.book.id, "slow-chosen")
    }

    /// Offline a choice that isn't downloaded stops at once (PO decision krt),
    /// and one while an episode plays fails as before: neither is tried again.
    func testAChoiceIsNotTriedAgainOfflineOrWhilePlaying() async throws {
        let settings = SettingsViewModel(audioPlayer: service, providerManager: .shared,
                                         settingsFilename: "SleepTimerPlayerTests.json", automaticallyLoad: false)
        let saved = service.settingsViewModel
        service.settingsViewModel = settings
        defer { service.settingsViewModel = saved }
        for way in ["offline", "playing"] {
            service.stopFromUser()
            service.error = nil
            service.lastTeardownTime = .distantPast
            settings.settings.offlineMode = way == "offline"
            if way == "offline" {
                try await playLastSeconds(ofEpisodeIn: "item")
                try await wait(15, "for the next one to fail") { service.error != nil }  // not downloaded either
                service.error = nil
            } else {
                let this = ABSEpisodeDTO(id: "b", title: "This", duration: length, pubDate: "Mon, 01 Jan 2024 00:00:00 +0000")
                let next = ABSEpisodeDTO(id: "next", title: "Next", duration: length, pubDate: "Tue, 02 Jan 2024 00:00:00 +0000")
                try await playPodcast(PodcastPlaybackContext(libraryItemId: "item", showTitle: "Show", episodes: [this, next]))
                noSignal.withLock { $0 = true }
            }
            defer { noSignal.withLock { $0 = false } }
            retryWaits = []
            try choose("chosen")
            try await wait(8, "for the error, \(way)") { service.error != nil }
            try await Task.sleep(nanoseconds: 500_000_000)
            XCTAssertNil(nextTry, way)
            XCTAssertEqual(retryWaits, [], way)
            if way == "offline" {
                XCTAssertEqual(service.error, "This episode isn't downloaded for offline listening.")
                XCTAssertFalse(service.isBuffering)
                // It still comes next, as on Android: Play opens it, not the episode after "b".
                service.error = nil
                LastPlayedItem.clear()
                service.resume()
                try await wait(8, "for the error again") { service.error != nil }
                XCTAssertEqual(service.error, "This episode isn't downloaded for offline listening.")
                XCTAssertEqual(LastPlayedItem.load(), .podcastEpisode(showId: "item", episodeId: "chosen"))
            }
            if way == "playing" {
                // Its end opens the next episode, not the failed choice.
                noSignal.withLock { $0 = false }
                service.audiobookFileEnded()
                try await waitForSound()
                XCTAssertEqual(service.audiobookSession?.book.id, "next")
            }
        }
        settings.settings.offlineMode = false
    }

    /// Neither a book nor an episode that takes long to open starts after a
    /// station was chosen, or after the sleep timer fired.
    func testASlowOpenComesTooLate() async throws {
        let auth = AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: "pid",
                                      loadTokens: { _ in .init(accessToken: "t", refreshToken: "t") }, saveTokens: { _, _ in }, clearTokens: { _ in })
        let api = AudiobookshelfAPI(host: host, auth: auth)
        let episode = ABSEpisodeDTO(id: "e", title: "E", duration: length, pubDate: nil)
        let context = PodcastPlaybackContext(libraryItemId: "slow", showTitle: "S", episodes: [episode])
        for isBook in [true, false] {
            for way in ["station", "timer"] {
                let what = "\(isBook ? "book" : "episode"), \(way)"
                service.stopFromUser()
                service.lastTeardownTime = .distantPast
                try await playRadio()
                let opened = server.requests.filter { $0.path.contains("/play") }.count
                if isBook {
                    service.playAudiobook(Audiobook(id: "slow", libraryItemId: "slow", libraryId: "L", title: "Slow", updatedAt: 0), via: api)
                } else {
                    service.playPodcastEpisode(episode, via: api, context: context)
                }
                try await wait(3, "for the request, \(what)") { server.requests.filter { $0.path.contains("/play") }.count > opened }
                if way == "station" {
                    service.play(channel: Channel(id: "live2", name: "live2", streamURL: server.url("/live2")))
                } else {
                    service.sleepPause(.minutes(5))
                }
                try await Task.sleep(nanoseconds: 2_000_000_000)
                XCTAssertNil(service.audiobookSession, what)
                if way == "station" {
                    try await waitForSound()
                    XCTAssertEqual(service.currentChannel?.id, "live2", what)
                } else {
                    try await assertSilent(for: 0.5, what)
                }
            }
        }
    }

    /// After an hour the access token in the file's URL has expired.
    func testReopeningAfterTheTokenHasExpired() async throws {
        for way in ["pause", "timer", "next file"] {
            validToken.withLock { $0 = nil }
            try await playBook([], at: way == "next file" ? 11 : 5, path: "/file")
            if way == "pause" { service.pause() }
            if way == "timer" { service.sleepPause(.minutes(5)) }
            let place = service.audiobookGlobalTime
            try await Task.sleep(nanoseconds: 500_000_000)  // the last sync still had the old one
            validToken.withLock { $0 = "new" }
            if way == "next file" {
                try await wait(12, "for the next file") { service.audiobookSession?.currentFile.index == 1 }
            } else {
                service.resume()
            }
            try await waitForSound()
            XCTAssertNil(service.error, way)
            if way != "next file" { try await waitForPlace(from: place, accuracy: 2, way) }
            service.stopFromUser()
        }
    }

    /// The token is checked before each opening.
    private var opens: Int { server.requests.filter { $0.path.contains("/me/progress/") }.count }
    private var opensWithNewToken: Int {
        server.requests.filter { $0.path.contains("/me/progress/") && $0.headers["authorization"] == "Bearer new" }.count
    }

    /// libVLC seeks at the address the file was opened with.
    func testSeekingAfterTheTokenHasExpired() async throws {
        XCTAssertGreaterThan(Self.m4b.count, 1_000_000)
        for (path, target) in [("/range", 300.0), ("/range", 415), ("/range", 419), ("/range", 420.4), ("/range-late", 300), ("/range-m4b", 300), ("/range-m4b", 415)] {
            validToken.withLock { $0 = nil }
            try await playBook([], at: 5, path: path, length: 421)
            try await Task.sleep(nanoseconds: 500_000_000)
            validToken.withLock { $0 = "new" }
            speaker.clear()
            service.seekAudiobook(toGlobal: target)
            if target < 420 {
                // First the reopen: until then, up to a second of the old place
                // still in the buffer passes for sound at the new one (/range-late).
                try await wait(12, "for the reopen, \(path) \(target)") { opensWithNewToken >= 1 }
                speaker.clear()  // the reopen starts at the target: count from there
                try await wait(12, "for \(path) \(target)") { service.isPlaying && speaker.seconds > 0.5 }
                try await waitForPlace(from: target + 0.5, accuracy: 1.5)
                XCTAssertEqual(service.audiobookSession?.currentFile.index, 0)
                XCTAssertEqual(opensWithNewToken, 1, "opened again once, \(path) \(target)")
            } else {  // so close to the end it goes on to the next file
                try await wait(12, "for the next file") { service.isPlaying && service.audiobookSession?.currentFile.index == 1 }
                XCTAssertEqual(opensWithNewToken, 2)
            }
            XCTAssertNil(service.error)
            service.stopFromUser()
            server.forgetRequests()
        }
    }

    /// Opening it again doesn't help either.
    func testSeekingIsRefusedTwice() async throws {
        for (way, target) in [("seeks", 300.0), ("seeks", 415), ("signed out", 415), ("no signal", 415)] {
            let what = "\(way), \(target)"
            service.error = nil
            server.forgetRequests()
            try await playBook([], at: 0, path: "/range", length: 421)
            switch way {
            case "no signal": noSignal.withLock { $0 = true }
            case "signed out":
                validToken.withLock { $0 = "new" }
                fallthrough
            default: refusesSeeks.withLock { $0 = true }
            }
            service.seekAudiobook(toGlobal: target)
            try await wait(20, "for the error, \(what)") { service.error != nil && !service.isActiveSession }
            let count = opens
            if way == "seeks" { XCTAssertEqual(count, 2, what) }
            XCTAssertFalse(service.isBuffering, what)
            XCTAssertEqual(service.audiobookSession?.currentFile.index, 0, what)
            XCTAssertEqual(service.audiobookGlobalTime, target, accuracy: 0.01, what)
            XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, target, accuracy: 0.01, what)
            XCTAssertFalse(service.error?.contains("127.0.0.1") ?? true, what)
            try await assertSilent(for: 1, what)
            XCTAssertEqual(opens, count, what)
            refusesSeeks.withLock { $0 = false }
            noSignal.withLock { $0 = false }
            validToken.withLock { $0 = nil }
            if way != "signed out" {
                service.resume()
                try await wait(12, "for \(what)") { service.isPlaying && service.audiobookGlobalTime > target + 0.3 }
                XCTAssertNil(service.error, what)
            }
            service.stopFromUser()
        }
    }

    func testAChoiceWinsOverOpeningAgainAfterASeek() async throws {
        for way in ["pause", "stop", "station", "seek"] {
            validToken.withLock { $0 = nil }
            server.forgetRequests()
            try await playBook([], at: 5, path: "/range", length: 421)
            try await Task.sleep(nanoseconds: 500_000_000)
            validToken.withLock { $0 = "new" }
            service.seekAudiobook(toGlobal: 300)
            try await wait(8, "for the new address, \(way)") { opens == 2 }
            XCTAssertTrue(service.isActiveSession && service.isBuffering, way)
            switch way {
            case "pause": service.togglePlayPause()
            case "stop": service.stopFromUser()
            case "station": service.play(channel: Channel(id: "live", name: "live", streamURL: server.url("/live?token=new")))
            default: service.seekAudiobook(toGlobal: 200)
            }
            if way == "pause" || way == "stop" { try await assertSilent(for: 1.5, way) } else { try await waitForSound() }
            XCTAssertNil(service.error, way)
            switch way {
            case "pause":
                XCTAssertEqual(service.audiobookGlobalTime, 300, accuracy: 0.01)
                service.resume()
                try await wait(12, "for 300") { service.isPlaying && service.audiobookGlobalTime > 300.3 }
            case "stop": XCTAssertNil(service.audiobookSession)
            case "station":
                try await Task.sleep(nanoseconds: 1_000_000_000)
                XCTAssertNil(service.audiobookSession)
                XCTAssertEqual(service.currentChannel?.id, "live")
            default:
                try await wait(12, "for 200") { service.audiobookTarget == nil && service.audiobookGlobalTime > 200.3 }
                XCTAssertLessThan(service.audiobookGlobalTime, 203 + speaker.seconds)
            }
            service.stopFromUser()
            service.lastTeardownTime = .distantPast
        }
    }

    // MARK: While a file waits for its token

    private func holdChecks() { checks.withLock { $0 = Checks(held: 0..<Int.max) } }
    private func release(from first: Int = 0) { checks.withLock { $0.held = 0..<first } }

    private func waitForChecks(_ count: Int, _ what: String = "", line: UInt = #line) async throws {
        try await wait(8, "for check \(count), \(what)", line: line) { checks.withLock { $0.count } >= count }
    }

    /// Lets every check through, and returns once the app has had the replies.
    private func releaseAll(_ api: AudiobookshelfAPI?) async {
        release()
        for _ in 0..<3 { await api?.checkToken(for: ABSEpisodeProgressKey(libraryItemId: "last")) }
    }

    /// Nothing of the first load may come through, whether it works or not.
    func testASeekWhileAFileWaits() async throws {
        for way in ["after Play", "just chosen", "no signal"] {
            service.stopFromUser()
            service.error = nil
            if way == "just chosen" {
                holdChecks()
                try openBook([], files: 3, at: 2, path: "/file")
            } else {
                try await playBook([], files: 3, at: 2, path: "/file")
                service.pause()
                holdChecks()
                service.resume()
            }
            try await waitForChecks(1, way)
            let session = try XCTUnwrap(service.audiobookSession)
            XCTAssertTrue(service.isBuffering, way)
            service.seekAudiobook(toGlobal: 9)
            XCTAssertEqual(session.lastSyncedGlobalTime, 9, accuracy: 0.01, way)
            if way == "no signal" {
                noSignal.withLock { $0 = true }
                release()
                try await wait(12, "for the error") { service.error != nil }
                XCTAssertFalse(service.isBuffering)
                XCTAssertFalse(service.isActiveSession)
                XCTAssertEqual(service.audiobookGlobalTime, 9, accuracy: 0.01)
                noSignal.withLock { $0 = false }
                service.resume()
            }
            var lowest = 99.0
            let published = service.$audiobookGlobalTime.sink { lowest = min(lowest, $0) }
            defer { published.cancel() }
            await releaseAll(session.api)
            try await waitForSound()
            try await wait(8, "for the place, \(way)") { service.audiobookTarget == nil && service.audiobookGlobalTime > 9.3 }
            XCTAssertLessThan(service.audiobookGlobalTime, 11.5 + speaker.seconds, way)
            XCTAssertGreaterThan(lowest, 8.5, way)
            XCTAssertEqual(session.currentFile.index, 0, way)
        }
    }

    /// To file 2 and back, or on to file 3. The first reply comes last.
    func testTwoSeeksAcrossFiles() async throws {
        for (target, file) in [(5.0, 0), (length * 2 + 3, 2)] {
            service.stopFromUser()
            try await playBook([], files: 3, at: 2, path: "/file")
            let session = try XCTUnwrap(service.audiobookSession)
            holdChecks()
            service.seekAudiobook(toGlobal: length + 5)
            try await waitForChecks(1)
            service.seekAudiobook(toGlobal: target)
            try await waitForChecks(2)
            release(from: 1)
            try await wait(8, "for \(target)") { service.isPlaying && service.audiobookGlobalTime > target + 0.3 }
            let player = service.mediaPlayer
            await releaseAll(session.api)
            XCTAssertTrue(service.mediaPlayer === player, "started again")
            XCTAssertEqual(session.currentFile.index, file)
            XCTAssertLessThan(service.audiobookGlobalTime, target + 4)
            XCTAssertNil(service.error)
        }
    }

    func testPlayTwiceStartsTheFileOnce() async throws {
        for way in ["play", "network", "tap"] {
            service.stopFromUser()
            try await playBook([], at: 5, path: "/file")
            service.pause()
            let place = service.audiobookGlobalTime
            let session = try XCTUnwrap(service.audiobookSession)
            let play = { [unowned self] in
                if way == "network" { service.networkPathMonitor.onTransition?("test") } else { service.resume() }
            }
            if way == "network" { service.movingOnSince = Date() }
            holdChecks()
            play()
            try await waitForChecks(1, way)
            XCTAssertTrue(service.isBuffering, way)
            if way == "tap" {  // on what now shows as Pause
                service.togglePlayPause()
                XCTAssertFalse(service.isBuffering)
                await releaseAll(session.api)
                try await assertSilent(for: 0.5)
                XCTAssertEqual(service.audiobookGlobalTime, place, accuracy: 0.01)
                continue
            }
            play()
            try await waitForChecks(2, way)
            release(from: 1)
            try await waitForSound()
            let player = service.mediaPlayer
            await releaseAll(session.api)
            XCTAssertTrue(service.mediaPlayer === player, "started again, \(way)")
        }
    }

    /// A book tapped by mistake, and then the station that is still on.
    func testTheSameStationWhileABookWaits() async throws {
        for isPaused in [false, true] {
            let what = isPaused ? "paused" : "playing"
            service.stopFromUser()
            service.lastTeardownTime = .distantPast
            try await playRadio()
            let station = try XCTUnwrap(service.currentChannel), player = service.mediaPlayer
            if isPaused { service.pause() }
            holdChecks()
            server.forgetRequests()
            try openBook([], at: 5, path: "/file")
            let api = service.audiobookSession?.api
            try await waitForChecks(1, what)
            service.play(channel: station)
            XCTAssertNil(service.audiobookSession, what)
            XCTAssertNil(service.currentAudiobook, what)
            XCTAssertEqual(service.playbackSource?.currentItem.displayTitle, station.name, what)
            await releaseAll(api)
            try await wait(3, "for the book's session to close") { server.requests.contains { $0.path.hasSuffix("/close") } }
            try await waitForSound()
            if !isPaused { XCTAssertTrue(service.mediaPlayer === player, "the station was never off") }
            XCTAssertFalse(service.isBuffering, what)
            service.pause()
            XCTAssertNotNil(service.radioHold, what)
            service.resume()
            try await waitForSound()
            XCTAssertEqual(service.currentChannel?.id, station.id, what)
            XCTAssertNil(service.audiobookSession, what)
        }
    }

    /// The station's reconnect doesn't take over from the book that was chosen.
    func testTheNetworkChangesWhileABookWaits() async throws {
        service.directStations.insert(server.url("/live"))
        defer { service.directStations.remove(server.url("/live")) }
        try await playRadio()
        service.lastPathReconnectTime = .distantPast
        holdChecks()
        try openBook([], at: 5, path: "/file")
        try await waitForChecks(1)
        service.networkPathMonitor.onTransition?("test")
        XCTAssertNotNil(service.audiobookSession)
        release()
        try await wait(8, "for the book") { service.isPlaying && service.audiobookGlobalTime > 5.3 }
    }

    /// The end of what was on isn't the end of the book that is being opened.
    func testASongEndsWhileABookWaits() async throws {
        let file = try XCTUnwrap(DownloadManager.resolveStoredPath("ending-song.mp3"))
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try audio.write(to: file)
        try NavidromeStore.shared.upsert(download: DownloadRecord(
            id: "ending-song", status: .completed, localPath: "ending-song.mp3", resumeOffset: 0, error: nil, createdAt: 0, updatedAt: 0))
        defer {
            try? NavidromeStore.shared.deleteDownload(forTrackID: "ending-song")
            try? FileManager.default.removeItem(at: file)
        }
        for song in ["a", "ending-song"] {
            service.stopFromUser()
            service.setQueue([makeTrack(id: song, title: "Song")], startIndex: 0, via: NavidromeAPI(host: host, username: "u", password: "p"))
            try await waitForSound()
            XCTAssertEqual(service.mediaPlayer.media?.url?.isFileURL, song == "ending-song")
            holdChecks()
            try openBook([], files: 3, at: length + 6, path: "/file")
            let session = try XCTUnwrap(service.audiobookSession), player = service.mediaPlayer
            try await waitForChecks(1, song)
            try await wait(20, "for the end of \(song)") {
                [.ended, .stopped].contains(player.state) && VLCAudioCallbackBridge.bufferedFrames == 0
            }
            service.syncState()
            XCTAssertTrue(service.audiobookSession === session, song)
            XCTAssertNil(service.error, song)
            XCTAssertTrue(service.isBuffering, song)
            XCTAssertEqual(session.currentFile.index, 1, song)
            XCTAssertEqual(session.lastSyncedGlobalTime, length + 6, accuracy: 0.01, song)
            if song == "a" {
                service.pause()
                XCTAssertEqual(service.audiobookGlobalTime, length + 6, accuracy: 0.01)
                service.resume()
            }
            await releaseAll(session.api)
            try await wait(8, "for the book after \(song)") { service.isPlaying && service.audiobookGlobalTime > length + 6.3 }
            XCTAssertLessThan(service.audiobookGlobalTime, length + 10, song)
        }
    }

    /// Play that comes to nothing: the network has 5 more minutes to come back.
    func testPlayStartsTheFiveMinutesAgain() async throws {
        isCutShort.withLock { $0 = true }
        defer { isCutShort.withLock { $0 = false }; noSignal.withLock { $0 = false } }
        try openBook([], files: 1, at: 17, path: "/long", length: length * 3)
        try await waitForSound()
        noSignal.withLock { $0 = true }
        try await wait(12, "for the error") { service.error != nil && !service.isActiveSession }
        let place = service.audiobookGlobalTime
        for isPlay in [false, true] {
            service.movingOnSince = try XCTUnwrap(service.movingOnSince).addingTimeInterval(-200)
            let player = service.mediaPlayer
            if isPlay { service.resume() } else { service.networkPathMonitor.onTransition?("test") }
            try await wait(8, "for another error") { service.mediaPlayer !== player && service.error != nil && !service.isBuffering }
            // Going on by itself isn't Play.
            XCTAssertEqual(try XCTUnwrap(service.movingOnSince).timeIntervalSinceNow, isPlay ? 0 : -200, accuracy: 20)
        }
        noSignal.withLock { $0 = false }
        isCutShort.withLock { $0 = false }
        service.networkPathMonitor.onTransition?("test")
        try await wait(8, "for the place") { service.isPlaying && service.audiobookGlobalTime > place + 0.3 }
    }

    /// With a token that works nothing is opened again, not even close to the end.
    func testSeekingWithAValidToken() async throws {
        try await playBook([], files: 1, at: 5, path: "/range", length: 421)
        let session = try XCTUnwrap(service.audiobookSession)
        for target in [300.0, 200, 418.5] {
            service.seekAudiobook(toGlobal: target)
            try await wait(8, "for \(target)") { service.audiobookTarget == nil && service.audiobookGlobalTime > target + 0.2 }
        }
        try await wait(12, "for the end") { service.audiobookSession == nil }
        XCTAssertEqual(session.lastSyncedGlobalTime, 421, accuracy: 0.01)
        XCTAssertEqual(opens, 1)
        XCTAssertNil(service.error)
    }

    /// Two tunnels don't finish a book.
    func testCutOffAtTheSamePlaceWithHoursLeft() async throws {
        defer { isCutShort.withLock { $0 = false } }
        // The last is sent whole, and the player takes its 42 s for the length.
        for (path, isCut) in [("/long", true), ("/long-unsized", true), ("/long", false)] {
            let what = "\(path), \(isCut)"
            isCutShort.withLock { $0 = isCut }
            service.error = nil
            try openBook([], at: isCut ? 17 : 38, path: path, length: 36_000)
            for end in 1...3 {
                try await wait(20, "for end \(end), \(what)") { service.error != nil && !service.isActiveSession }
                XCTAssertEqual(service.audiobookGlobalTime, isCut ? 20 : 41, accuracy: 2, what)
                XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, service.audiobookGlobalTime, accuracy: 0.01, what)
                XCTAssertEqual(service.audiobookSession?.currentFile.index, 0, what)
                service.error = nil
                if end < 3 { service.resume() }
            }
            service.stopFromUser()
        }
    }

    /// The server may say a file is longer than it is.
    func testAFileShorterThanTheServerSays() async throws {
        // 421 of 434 s, and the player knows.
        try openBook([], at: 416, path: "/longer", length: 434)
        try await wait(20, "for the next file") { service.audiobookSession?.currentFile.index == 1 }
        XCTAssertNil(service.error)
        service.stopFromUser()

        // Half is missing.
        try openBook([], at: 38, path: "/long", length: 84)
        for _ in 1...2 {
            try await wait(20, "for the error") { service.error != nil && !service.isActiveSession }
            XCTAssertEqual(service.audiobookSession?.currentFile.index, 0)
            service.error = nil
            service.resume()
        }
    }

    func testWhatCountsAsTheEnd() {
        func hasEnded(_ place: Double, _ server: Double?, _ player: Double?, again: Bool = false) -> Bool {
            AudioPlayerService.hasEnded(at: place, serverLength: server, playerLength: player, isSecondEnd: again)
        }
        XCTAssertTrue(hasEnded(3591, 3600, nil))
        XCTAssertFalse(hasEnded(3589, 3600, nil))
        // Hours left.
        XCTAssertFalse(hasEnded(18_000, 36_000, nil, again: true))
        XCTAssertFalse(hasEnded(18_000, 36_000, 36_000, again: true))
        XCTAssertFalse(hasEnded(18_000, 36_000, 18_001, again: true))
        // 3% missing.
        XCTAssertTrue(hasEnded(1790, 1850, 1791))
        XCTAssertFalse(hasEnded(1790, 1850, 1850, again: true))
        XCTAssertFalse(hasEnded(1790, 1850, nil))
        XCTAssertTrue(hasEnded(1790, 1850, nil, again: true))
        // Far past the player's own length isn't its end, a little past is (beads_mobilemusic-oe4u).
        XCTAssertFalse(hasEnded(1790, 1850, 1775))
        XCTAssertTrue(hasEnded(1790, 1850, 1781))
        // The server doesn't know.
        XCTAssertTrue(hasEnded(50, nil, 51))
        XCTAssertFalse(hasEnded(50, nil, 100, again: true))
        XCTAssertTrue(hasEnded(50, nil, nil))
    }

    func testASecondEndAtTheSamePlace() async throws {
        try await playBook([], at: 5)
        let session = try XCTUnwrap(service.audiobookSession)
        XCTAssertFalse(service.isSecondEnd(at: 5))
        session.lostAt = .init(place: 5, networkChanges: service.networkPathMonitor.changes)
        XCTAssertTrue(service.isSecondEnd(at: 6.9))
        XCTAssertFalse(service.isSecondEnd(at: 7.1))
        service.networkPathMonitor.changes += 1
        XCTAssertFalse(service.isSecondEnd(at: 5))
    }

    /// beads_mobilemusic-6ccp: the connection goes quiet without closing, as when Wi-Fi gives way to
    /// cellular. It counts as cut off, as on Android: shown paused, and opened again at the place
    /// heard, at once when the network changed meanwhile, else when it does.
    func testABookWhoseConnectionGoesQuietOpensAgainByItself() async throws {
        defer { isCutShort.withLock { $0 = false }; goesQuiet.withLock { $0 = false }; quietPart.withLock { $0 = 0.5 } }
        // "long before": 28 s were received at once, which play on for longer than the 30 s window
        // after the change before the cut.
        for way in ["changed before", "changed long before", "changed after", "paused"] {
            service.stopFromUser()
            service.error = nil
            service.lastPathTransition = .distantPast
            let isLong = way == "changed long before"
            quietPart.withLock { $0 = 2.0 / 3 }
            isCutShort.withLock { $0 = !isLong }
            goesQuiet.withLock { $0 = true }
            try openBook([], at: isLong ? 0 : 17, path: "/long", length: length * 3, item: "item")
            try await waitForSound()
            if way.hasPrefix("changed") && way.hasSuffix("before") { service.networkPathMonitor.onTransition?("test") }
            XCTAssertTrue(service.isActiveSession, way)
            isCutShort.withLock { $0 = false }
            goesQuiet.withLock { $0 = false }  // the next connection is fine
            let opens = server.requests.filter { $0.path.hasPrefix("/long") }.count
            if way == "paused" {  // while it waits for more: it stays paused
                try await wait(12, "for the stall, at \(service.audiobookGlobalTime)") { service.audiobookGlobalTime > 19.5 }
                try await Task.sleep(nanoseconds: 3_000_000_000)
                service.pause()
                service.networkPathMonitor.onTransition?("test")
                try await assertSilent(for: 10, way)
                XCTAssertNil(service.error, way)
                XCTAssertEqual(server.requests.filter { $0.path.hasPrefix("/long") }.count, opens, way)
                XCTAssertEqual(service.audiobookGlobalTime, 21, accuracy: 1.5, way)
                continue
            }
            if way == "changed after" {
                try await wait(25, "for the cut, \(way)") { service.error != nil && !service.isActiveSession }
                XCTAssertEqual(service.error, "The connection was lost. Press Play to go on from here.", way)
                XCTAssertFalse(service.isBuffering, way)
                XCTAssertEqual(service.audiobookGlobalTime, 21, accuracy: 1.5, way)
                XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, service.audiobookGlobalTime, accuracy: 0.01, way)
                try await assertSilent(for: 1, way)
                service.networkPathMonitor.onTransition?("test")
            }
            // Where the first connection's 21 s (28 s) ran out, not earlier.
            try await wait(isLong ? 45 : 25, "for the book to go on, \(way)") {
                service.isPlaying && server.requests.filter { $0.path.hasPrefix("/long") }.count > opens
            }
            XCTAssertEqual(service.audiobookGlobalTime, isLong ? 28 : 21, accuracy: 1.5, way)
            try await waitForSound()
            XCTAssertEqual(server.requests.filter { $0.path.hasPrefix("/long") }.count, opens + 1, way)
            XCTAssertEqual(service.audiobookSession?.currentFile.index, 0, way)
            XCTAssertNil(service.error, way)
        }
    }

    /// beads_mobilemusic-zzfn: nothing that was on its way starts or queues a place afterwards.
    func testNothingGoesOnAfterDeleteAllMyData() async throws {
        for way in ["file loading", "book opening", "next episode", "connection lost", "downloaded book"] {
            service.stopFromUser()
            service.error = nil
            service.lastTeardownTime = .distantPast
            service.updateBufferDuration(1)
            let opened = server.requests.filter { $0.path.contains("/play") }.count
            var due: (@MainActor () -> Void)?  // the next try to open the next episode
            switch way {
            case "file loading":
                holdChecks()
                try openBook([], path: "/file")
                try await waitForChecks(1, way)
            case "book opening", "next episode":
                try await playLastSeconds(ofEpisodeIn: "slow")
                if way == "next episode" {
                    service.audiobookFileEnded()
                } else {
                    let api = try XCTUnwrap(service.audiobookSession?.api)
                    service.playAudiobook(Audiobook(id: "slow", libraryItemId: "slow", libraryId: "L", title: "Slow", updatedAt: 0), via: api)
                }
                try await wait(3, "for the request, \(way)") { server.requests.filter { $0.path.contains("/play") }.count > opened }
            case "connection lost":
                try await playLastSeconds(ofEpisodeIn: "item")
                noSignal.withLock { $0 = true }
                defer { noSignal.withLock { $0 = false } }
                due = try await dueTry(way)
                XCTAssertNotNil(service.movingOnSince)
            default:
                try await playBook([], at: 5)
            }
            let providers = ProviderManager(
                automaticallyLoad: false,
                customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }), store: .inMemory())
            let settings = SettingsViewModel(
                audioPlayer: service, providerManager: providers,
                settingsFilename: Constants.StorageKeys.settings, automaticallyLoad: false)
            await DataDeletionService.deleteAllData(settingsViewModel: settings, providerManager: providers)
            release()
            service.lastPathReconnectTime = .distantPast
            service.networkPathMonitor.onTransition?("test")
            due?()
            service.syncState()
            try await assertSilent(for: 2, way)
            XCTAssertNil(service.audiobookSession, way)
            XCTAssertNil(service.movingOnSince, way)
            XCTAssertNil(LastPlayedItem.load(), way)
            await service.progressEnqueue?.value
            let isEmpty = await ABSProgressSyncQueue.shared.isEmpty
            XCTAssertTrue(isEmpty, way)
        }
    }

    func testASyncRemovesOlderQueuedPlaces() async throws {
        let queue = ABSProgressSyncQueue.shared
        let account = AudiobookshelfAPI.queueTest(host: host.absoluteString, name: "u", account: "pid")  // the book's
        let justNow = Int64(Date().timeIntervalSince1970 * 1000)  // after any earlier test's Delete All
        for item in ["queued", "another"] {
            await queue.enqueue(ABSProgressUpdate(libraryItemId: item, currentTime: 1, duration: length, lastUpdate: justNow), via: account)
        }
        try openBook([], at: 5, path: "/file", item: "queued")
        try await waitForSound()
        service.pause()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let place = await queue.pendingPosition(forBook: "queued", via: account)
        let another = await queue.pendingPosition(forBook: "another", via: account)
        XCTAssertNil(place)
        XCTAssertEqual(another, 1)
        for item in ["queued", "another"] {
            await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: item), before: Date(), via: account)
        }
    }

    // MARK: beads_mobilemusic-d97g: what Play with nothing loaded reopens, which nobody tapped

    private func unaskedAPI() -> AudiobookshelfAPI {
        AudiobookshelfAPI(host: host, auth: AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: "pid",
            loadTokens: { _ in .init(accessToken: "t", refreshToken: "t") }, saveTokens: { _, _ in }, clearTokens: { _ in }))
    }

    private func finishedBook(_ id: String) -> Audiobook {
        Audiobook(id: id, libraryItemId: id, libraryId: "L", title: "B", duration: 42.12, isFinished: true, updatedAt: 0)
    }

    /// As Android's resumeUnasked: a finished book isn't started over, and no session is opened for it.
    func testAFinishedBookNobodyTappedStartsNothing() async throws {
        service.playAudiobook(finishedBook("done"), via: unaskedAPI(), unasked: true)
        try await wait { service.openingGeneration == nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(service.audiobookSession)
        XCTAssertNil(service.error)
        XCTAssertFalse(server.requests.contains { $0.path.contains("/play") })
    }

    /// Finished on the server, then started again offline: the flush sends the queued place, and the
    /// book opens, as on Android, where the check comes after the flush.
    func testAFinishedBookStartedAgainOfflineReopens() async throws {
        let queue = ABSProgressSyncQueue.shared
        let account = AudiobookshelfAPI.queueTest(host: host.absoluteString, name: "u", account: "pid")
        let key = ABSEpisodeProgressKey(libraryItemId: "again")
        await queue.removeOutdated(key, before: Date(), via: account)
        takesBatches.withLock { $0 = true }
        defer { takesBatches.withLock { $0 = false } }
        let justNow = Int64(Date().timeIntervalSince1970 * 1000)
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "again", currentTime: 5, duration: 42.12, lastUpdate: justNow), via: account)
        service.playAudiobook(finishedBook("again"), via: unaskedAPI(), unasked: true)
        try await wait { service.audiobookSession?.book.id == "again" }
        XCTAssertTrue(server.requests.contains { $0.path.hasSuffix("/batch/update") }, "the place was sent")
        await queue.removeOutdated(key, before: Date(), via: account)
    }

    /// Its end place was queued (finished offline), the flush sends it, and the server then says finished:
    /// nothing starts, though the book's progress, fetched before the flush, didn't say so.
    func testABookFinishedOfflineStartsNothingOnceTheFlushLands() async throws {
        let queue = ABSProgressSyncQueue.shared
        let account = AudiobookshelfAPI.queueTest(host: host.absoluteString, name: "u", account: "pid")
        let key = ABSEpisodeProgressKey(libraryItemId: "finished-b")
        await queue.removeOutdated(key, before: Date(), via: account)
        takesBatches.withLock { $0 = true }
        defer { takesBatches.withLock { $0 = false } }
        let justNow = Int64(Date().timeIntervalSince1970 * 1000)
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "finished-b", currentTime: 42.12, duration: 42.12, isFinished: true, lastUpdate: justNow), via: account)
        let book = Audiobook(id: "finished-b", libraryItemId: "finished-b", libraryId: "L", title: "B", duration: 42.12, updatedAt: 0)
        service.playAudiobook(book, via: unaskedAPI(), unasked: true)
        try await wait { service.openingGeneration == nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(server.requests.contains { $0.path.hasSuffix("/batch/update") }, "the place was sent")
        XCTAssertNil(service.audiobookSession)
        XCTAssertNil(service.error)
        XCTAssertFalse(server.requests.contains { $0.path.contains("/play") })
        await queue.removeOutdated(key, before: Date(), via: account)
    }

    func testAFinishedEpisodeNobodyTappedStartsNothing() async throws {
        let episode = ABSEpisodeDTO(id: "ep", title: "E", duration: 42.12, pubDate: nil)
        service.playPodcastEpisode(episode, via: unaskedAPI(), context: PodcastPlaybackContext(libraryItemId: "finished", showTitle: "S", episodes: [episode]),
                                   unasked: true)
        try await wait { service.openingGeneration == nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(service.audiobookSession)
        XCTAssertNil(service.error)
        XCTAssertFalse(server.requests.contains { $0.path.contains("/play") })
    }

    /// A book nobody tapped that can't be opened shows no error, as Android's resumeUnasked.
    func testAnUnaskedBookThatFailsToOpenShowsNoError() async throws {
        noSignal.withLock { $0 = true }
        defer { noSignal.withLock { $0 = false } }
        service.playAudiobook(Audiobook(id: "x", libraryItemId: "x", libraryId: "L", title: "X", updatedAt: 0), via: unaskedAPI(), unasked: true)
        try await wait { server.requests.contains { $0.path.contains("/play") } }
        try await wait { service.openingGeneration == nil }
        XCTAssertNil(service.error)
        XCTAssertNil(service.audiobookSession)
    }

    // MARK: beads_mobilemusic-mla2: switching books

    /// Book A's last place goes out (or waits in the queue) before its session is closed: the server
    /// no longer knows the session, or fails with a 5xx (review of PR #58, point 2).
    func testSwitchingBooksSendsTheLastPlaceFirst() async throws {
        for sessionID in ["expired-a", "failing-a"] {
            service.stopFromUser()
            try await switchBooks(from: sessionID)
        }
    }

    private func switchBooks(from sessionID: String) async throws {
        let queue = ABSProgressSyncQueue.shared
        let account = AudiobookshelfAPI.queueTest(host: host.absoluteString, name: "u", account: "pid")  // the book's
        await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "first"), before: Date(), via: account)
        // The server doesn't take the place, so it can only be queued.
        try openBook([], files: 3, at: 2, path: "/file", sessionID: sessionID, item: "first")
        try await waitForSound()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let api = try XCTUnwrap(service.audiobookSession?.api)
        let atSwitch = service.audiobookCurrentGlobalTime
        service.playAudiobook(Audiobook(id: "second", libraryItemId: "second", libraryId: "L", title: "Second", updatedAt: 0), via: api)
        try await wait { service.audiobookSession?.book.id == "second" }
        try await wait(4, "for the close") { server.requests.contains { $0.path.hasSuffix("/session/\(sessionID)/close") } }
        let paths = server.requests.map(\.path)
        let sync = paths.lastIndex { $0.hasSuffix("/session/\(sessionID)/sync") }
        let close = paths.firstIndex { $0.hasSuffix("/session/\(sessionID)/close") }
        XCTAssertNotNil(sync, "the last place was sent")
        XCTAssertLessThan(sync ?? .max, close ?? -1, "before the session was closed")
        var queued: Double?
        for _ in 0..<100 where queued == nil {
            queued = await queue.pendingPosition(forBook: "first", via: account)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let place = try XCTUnwrap(queued, "the place the server didn't take waits in the queue, \(sessionID)")
        XCTAssertGreaterThan(place, atSwitch - 0.5)
        XCTAssertLessThan(place, atSwitch + 2)
        await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "first"), before: Date(), via: account)
    }

    /// The server no longer knows the session of a paused book: it is opened again, and the place
    /// the server didn't take waits in the queue (second review of PR #58, point 2).
    func testAPlaceOfAnExpiredSessionIsQueued() async throws {
        let queue = ABSProgressSyncQueue.shared
        let account = AudiobookshelfAPI.queueTest(host: host.absoluteString, name: "u", account: "pid")  // the book's
        await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "lapsed"), before: Date(), via: account)
        try openBook([], files: 3, at: 2, path: "/file", sessionID: "expired-p", item: "lapsed")
        try await waitForSound()
        service.pause()
        let paused = service.audiobookGlobalTime
        try await wait(4, "for the new session") { service.audiobookSession?.sessionID == "fresh" }
        var queued: Double?
        for _ in 0..<100 where queued == nil {
            queued = await queue.pendingPosition(forBook: "lapsed", via: account)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(try XCTUnwrap(queued, "the place waits in the queue"), paused, accuracy: 0.01)
        await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "lapsed"), before: Date(), via: account)
    }

    // MARK: beads_mobilemusic-x28s: an item's places go out one at a time, the newest only

    private func syncs(of session: String) -> [Date] {
        server.requests.filter { $0.path.hasSuffix("/session/\(session)/sync") }.map(\.date)
    }

    /// A pause sync on a slow network, then two quick seeks: the older place can't land last, the one
    /// passed over isn't sent, and each is in the queue before it is sent (Android's utgc).
    func testAnItemsPlacesGoOutOneAtATimeTheNewestOnly() async throws {
        let queue = ABSProgressSyncQueue.shared
        let account = AudiobookshelfAPI.queueTest(host: host.absoluteString, name: "u", account: "pid")  // the book's
        let key = ABSEpisodeProgressKey(libraryItemId: "held")
        await queue.removeOutdated(key, before: Date(), via: account)
        try openBook([], files: 3, at: 2, path: "/file", sessionID: "held", item: "held")
        try await waitForSound()
        let before = syncs(of: "held").count
        service.pause()
        let paused = service.audiobookGlobalTime
        try await wait(2, "for the pause's sync") { syncs(of: "held").count == before + 1 }
        let queued = await queue.pendingPosition(forBook: "held", via: account)
        XCTAssertEqual(try XCTUnwrap(queued, "queued before it is sent"), paused, accuracy: 0.01)
        service.seekAudiobook(toGlobal: 5)
        service.seekAudiobook(toGlobal: 7)
        try await wait(4, "for the newest place") { syncs(of: "held").count >= before + 2 }
        var left = await queue.pendingPosition(forBook: "held", via: account)
        for _ in 0..<150 where left != nil {  // until the newest is sent and out of the queue
            try await Task.sleep(nanoseconds: 20_000_000)
            left = await queue.pendingPosition(forBook: "held", via: account)
        }
        XCTAssertNil(left, "sent, so out of the queue")
        let sent = syncs(of: "held").dropFirst(before)
        XCTAssertEqual(sent.count, 2, "the place passed over isn't sent")
        if sent.count == 2 { XCTAssertGreaterThan(sent.last!.timeIntervalSince(sent.first!), 0.9, "one at a time") }
        await queue.removeOutdated(key, before: Date(), via: account)
    }

    /// parity-b0w: a seek forward isn't listened to (Android's seekTo). Played a moment from 2 and
    /// moved to 400: what is sent as listened is at most the time gone by, not the 395 s skipped.
    /// Then back to 5: the time played before it counts.
    func testASeekForwardIsNotCountedAsListened() async throws {
        let account = AudiobookshelfAPI.queueTest(host: host.absoluteString, name: "u", account: "pid")  // the book's
        let key = ABSEpisodeProgressKey(libraryItemId: "skipped")
        let rate = AudioPlayerService.playbackRate
        AudioPlayerService.playbackRate = 1  // a rate left by another run
        defer { AudioPlayerService.playbackRate = rate }
        let opened = Date()
        try openBook([], files: 1, at: 5, path: "/range", length: 421, sessionID: "skipped", item: "skipped")
        try await waitForSound()
        try await wait(8, "for the place to move on") { service.audiobookCurrentGlobalTime > 6.5 }
        let before = syncs(of: "skipped").count
        let played = service.audiobookCurrentGlobalTime - 5
        service.seekAudiobook(toGlobal: 400)
        try await wait(2, "for the seek's sync") { syncs(of: "skipped").count > before }
        let body = try XCTUnwrap(server.requests.last { $0.path.hasSuffix("/session/skipped/sync") }?.body)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let listened = try XCTUnwrap(sent["timeListened"] as? Double)
        XCTAssertGreaterThan(listened, 1, "what was played counts")
        XCTAssertLessThanOrEqual(listened, Date().timeIntervalSince(opened), "no more than the time gone by")
        XCTAssertEqual(listened, played, accuracy: 0.3, "what was played, up to the seek; not the time it took to open")
        XCTAssertEqual(try XCTUnwrap(sent["currentTime"] as? Double), 400, accuracy: 0.5)

        // Back: what was played from 400 up to the seek counts, the jump back is no time.
        try await wait(8, "for the place to move on from 400") { service.audiobookCurrentGlobalTime > 401.5 }
        let synced = syncs(of: "skipped").count
        let playedOn = service.audiobookCurrentGlobalTime - 400
        service.seekAudiobook(toGlobal: 5)
        try await wait(2, "for the seek back's sync") { syncs(of: "skipped").count > synced }
        let back = try XCTUnwrap(server.requests.last { $0.path.hasSuffix("/session/skipped/sync") }?.body)
        let backSent = try XCTUnwrap(JSONSerialization.jsonObject(with: back) as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(backSent["timeListened"] as? Double), playedOn, accuracy: 0.3)
        service.stopFromUser()
        await ABSProgressSyncQueue.shared.removeOutdated(key, before: Date(), via: account)
    }

    /// Stopped while an older place is on its way: the last one goes at once, the session is closed
    /// after it, and it is sent again once the older one is done (Android's kpl5), also when a
    /// library flush sent it from the queue meanwhile (review of PR #62, F1).
    func testTheLastPlaceGoesAtOnceAndAgainAfterAnOlderOne() async throws {
        let queue = ABSProgressSyncQueue.shared
        let account = AudiobookshelfAPI.queueTest(host: host.absoluteString, name: "u", account: "pid")  // the book's
        let key = ABSEpisodeProgressKey(libraryItemId: "held-last")
        await queue.removeOutdated(key, before: Date(), via: account)
        try openBook([], files: 3, at: 2, path: "/file", sessionID: "held-last", item: "held-last")
        try await waitForSound()
        let before = syncs(of: "held-last").count
        service.pause()
        try await wait(2, "for the pause's sync") { syncs(of: "held-last").count == before + 1 }
        let batches = server.requests.filter { $0.path.hasSuffix("/batch/update") }.count
        takesBatches.withLock { $0 = true }
        defer { takesBatches.withLock { $0 = false } }
        service.stopFromUser()
        try await wait(0.5, "for the last place, at once") { syncs(of: "held-last").count == before + 2 }
        MockURLProtocolHandler.responder = { request in  // the item is there
            request.httpMethod == "GET" ? .init(json: #"{"id":"\#(request.url!.lastPathComponent)"}"#) : .init(json: "{}")
        }
        defer { MockURLProtocolHandler.reset() }
        let flushed = await queue.flush(via: account)  // the library opens: the last place goes, out of the queue
        XCTAssertTrue(flushed)
        try await wait(4, "for the close") { server.requests.contains { $0.path.hasSuffix("/session/held-last/close") } }
        try await wait(4, "for it again") { server.requests.filter { $0.path.hasSuffix("/batch/update") }.count > batches }
        let sent = syncs(of: "held-last").dropFirst(before)
        let close = server.requests.first { $0.path.hasSuffix("/session/held-last/close") }?.date ?? .distantPast
        let again = server.requests.last { $0.path.hasSuffix("/batch/update") }?.date ?? .distantPast
        XCTAssertGreaterThan(close, sent.last ?? .distantFuture, "closed after the last place")
        XCTAssertGreaterThan(again.timeIntervalSince(sent.first ?? .distantFuture), 0.9, "again after the older one")
        var left = await queue.pendingPosition(forBook: "held-last", via: account)
        for _ in 0..<150 where left != nil {
            try await Task.sleep(nanoseconds: 20_000_000)
            left = await queue.pendingPosition(forBook: "held-last", via: account)
        }
        XCTAssertNil(left, "the server took it again")
        await queue.removeOutdated(key, before: Date(), via: account)
    }

    /// Picking the book that is playing again: /play answers with the server's place, which is
    /// older than the one heard here (second review of PR #58, point 14).
    func testPickingThePlayingBookAgainGoesOnFromHere() async throws {
        try openBook([], files: 3, at: 6, path: "/file", item: "again")
        try await waitForSound()
        try await Task.sleep(nanoseconds: 500_000_000)
        let api = try XCTUnwrap(service.audiobookSession?.api)
        let picked = service.audiobookCurrentGlobalTime
        service.playAudiobook(Audiobook(id: "again", libraryItemId: "again", libraryId: "L", title: "Book", updatedAt: 0), via: api)
        try await wait { service.audiobookSession?.sessionID == "fresh" }
        XCTAssertGreaterThan(service.audiobookGlobalTime, picked - 0.5, "the server says 0")
    }

    // MARK: beads_mobilemusic-no7b: an episode opens at its queued place, never the list's older one

    private func episodeAPI() -> AudiobookshelfAPI {
        AudiobookshelfAPI(host: host, auth: AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: "pid",
            loadTokens: { _ in .init(accessToken: "t", refreshToken: "t") }, saveTokens: { _, _ in }, clearTokens: { _ in }))
    }

    /// Heard offline to 20 s and queued; opened online from a list that says 5 s (the server, 0): the queue
    /// goes out before the session opens, and as the server didn't take it, the episode starts at 20 s.
    func testAnEpisodeOpenedOnlineSendsTheQueueAndStartsAtTheQueuedPlace() async throws {
        let queue = ABSProgressSyncQueue.shared
        let account = AudiobookshelfAPI.queueTest(host: host.absoluteString, name: "u", account: "pid")
        let key = ABSEpisodeProgressKey(libraryItemId: "show-q", episodeId: "ep")
        await queue.removeOutdated(key, before: Date(), via: account)
        let justNow = Int64(Date().timeIntervalSince1970 * 1000)
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "show-q", episodeId: "ep", currentTime: 20, duration: 42.12, lastUpdate: justNow), via: account)
        let episode = ABSEpisodeDTO(id: "ep", title: "E", duration: 42.12, pubDate: nil)
        service.playPodcastEpisode(episode, via: episodeAPI(), context: PodcastPlaybackContext(libraryItemId: "show-q", showTitle: "S", episodes: [episode]), listPlace: ABSMediaProgressDTO(currentTime: 5))
        try await wait { service.audiobookSession?.book.id == "ep" }
        XCTAssertEqual(service.audiobookGlobalTime, 20, accuracy: 0.01)
        let paths = server.requests.map(\.path)
        let batch = paths.firstIndex { $0.hasSuffix("/batch/update") }
        let play = paths.firstIndex { $0.contains("/play") }
        XCTAssertNotNil(batch, "the queue was sent")
        XCTAssertLessThan(batch ?? .max, play ?? -1, "before the session opened")
        await queue.removeOutdated(key, before: Date(), via: account)
    }

    /// Offline (the server can't be reached), a row loaded at 1 s is tapped again after the downloaded
    /// episode was heard to 3 s and queued: it starts at 3 s, and the next sync can't put 1 s in the queue.
    /// (Past 4 s, 10 s from the end of the 14 s file, it would start over.)
    func testAnEpisodesDownloadFallbackStartsAtTheQueuedPlaceNotTheLists() async throws {
        let store = NavidromeStore.shared
        let file = try XCTUnwrap(DownloadManager.resolveStoredPath("no7b.mp3"))
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try audio.write(to: file)
        let id = AudiobookDownloadRecord.episodeRecordID(showID: "show-d", episodeID: "ep")
        let part = AudiobookDownloadFile(index: 0, ino: "1", startOffset: 0, duration: length, localPath: "no7b.mp3")
        try store.upsert(audiobookDownload: AudiobookDownloadRecord(id: id, title: "E", status: .completed, files: [part], chapters: [], createdAt: 0, updatedAt: 0, accountID: "pid"))
        defer {
            try? store.deleteAudiobookDownload(forBook: id, accountID: "pid")
            try? FileManager.default.removeItem(at: file)
        }
        let queue = ABSProgressSyncQueue.shared
        let account = AudiobookshelfAPI.queueTest(host: host.absoluteString, name: "u", account: "pid")
        let key = ABSEpisodeProgressKey(libraryItemId: "show-d", episodeId: "ep")
        await queue.removeOutdated(key, before: Date(), via: account)
        let justNow = Int64(Date().timeIntervalSince1970 * 1000)
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "show-d", episodeId: "ep", currentTime: 3, duration: length, lastUpdate: justNow), via: account)
        noSignal.withLock { $0 = true }
        defer { noSignal.withLock { $0 = false } }
        let episode = ABSEpisodeDTO(id: "ep", title: "E", duration: length, pubDate: nil)
        service.playPodcastEpisode(episode, via: episodeAPI(), context: PodcastPlaybackContext(libraryItemId: "show-d", showTitle: "S", episodes: [episode]), listPlace: ABSMediaProgressDTO(currentTime: 1, lastUpdate: justNow - 1_000))
        try await wait(15, "for the download") { service.audiobookSession?.isOffline == true && service.audiobookSession?.book.id == "ep" }
        XCTAssertEqual(service.audiobookGlobalTime, 3, accuracy: 0.01)
        await queue.removeOutdated(key, before: Date(), via: account)
    }

    // MARK: parity-txt: an offline open starts from the newest place by time

    /// A downloaded copy (saved place 1 s, saved long ago) of `item`, opened with no signal from a list that
    /// shows 4 s, newer by time: it starts at 4 s, the list's.
    private func openOfflineFromANewerList(item: String, file name: String, open: (AudiobookshelfAPI, ABSMediaProgressDTO) -> Void) async throws {
        let store = NavidromeStore.shared
        let file = try XCTUnwrap(DownloadManager.resolveStoredPath(name))
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try audio.write(to: file)
        let part = AudiobookDownloadFile(index: 0, ino: "1", startOffset: 0, duration: length, localPath: name)
        try store.upsert(audiobookDownload: AudiobookDownloadRecord(id: item, title: "T", status: .completed, files: [part], chapters: [], createdAt: 0, updatedAt: 0, currentTime: 1, accountID: "pid"))
        defer {
            try? store.deleteAudiobookDownload(forBook: item, accountID: "pid")
            try? FileManager.default.removeItem(at: file)
        }
        noSignal.withLock { $0 = true }
        defer { noSignal.withLock { $0 = false } }
        open(episodeAPI(), ABSMediaProgressDTO(currentTime: 4, lastUpdate: Int64(Date().timeIntervalSince1970 * 1000)))
        try await wait(15, "for the download") { service.audiobookSession?.isOffline == true }
        XCTAssertEqual(service.audiobookGlobalTime, 4, accuracy: 0.01)
        service.stopFromUser()
    }

    func testABookOpenedOfflineStartsAtTheNewerListPlace() async throws {
        try await openOfflineFromANewerList(item: "txt-book", file: "txt-book.mp3") { api, list in
            service.playAudiobook(Audiobook(id: "txt-book", libraryItemId: "txt-book", libraryId: "L", title: "B", updatedAt: 0), via: api, listPlace: list)
        }
    }

    func testAnEpisodeOpenedOfflineStartsAtTheNewerListPlace() async throws {
        let id = AudiobookDownloadRecord.episodeRecordID(showID: "txt-show", episodeID: "ep")
        try await openOfflineFromANewerList(item: id, file: "txt-episode.mp3") { api, list in
            let episode = ABSEpisodeDTO(id: "ep", title: "E", duration: length, pubDate: nil)
            service.playPodcastEpisode(episode, via: api, context: PodcastPlaybackContext(libraryItemId: "txt-show", showTitle: "S", episodes: [episode]), listPlace: list)
        }
    }

    // MARK: beads_mobilemusic-emso (parity-t68.59): another app takes the sound for good

    /// iOS sends no .ended, or one without shouldResume, before or after the ride-out: the song stays loaded and
    /// paused at its place, the timer keeps its time, nothing starts anything, the car neither (as Android's
    /// ResumptionPolicy), and Play goes on from there. A call's end with shouldResume still goes on with it.
    func testAnotherAppTakingTheSoundKeepsTheSongPausedInPlace() async throws {
        let startup = Channel(id: "startup", name: "Startup", streamURL: server.url("/live"))
        for ending in ["none", "no resume", "early no resume", "call"] {
            service.stopFromUser()
            try await playTracks()
            countDown(300)
            try await wait(8, ending) { service.mediaPlayer.time.intValue > 5_000 }
            try await post(.began)
            let place = try XCTUnwrap(service.interruptedElapsedSeconds, ending)
            if ending == "early no resume" { try await post(.ended) }
            try await Task.sleep(nanoseconds: 1_500_000_000)  // past the ride-out, bufferDuration 1 s
            if ending == "no resume" { try await post(.ended) }
            if ending == "call" {
                try await post(.ended, shouldResume: true)
                try await waitForSound()
                XCTAssertEqual(service.currentTrack?.id, "a", ending)
                continue
            }
            service.sleepTimer.tick()
            let left = remaining
            try await assertSilent(for: 1.5, ending)
            XCTAssertEqual(service.currentTrack?.id, "a", "still loaded, \(ending)")
            XCTAssertEqual(service.trackElapsed, place, accuracy: 0.5, "at its place, \(ending)")
            XCTAssertEqual(remaining, left, accuracy: 0.001, "the timer keeps its time, \(ending)")
            XCTAssertFalse(service.playStartupStation(startup, in: [startup]), ending)
            XCTAssertTrue(service.hasActivePlayback, "what the car's resume looks at, \(ending)")
            service.resume()
            try await waitForSound()
            XCTAssertEqual(service.currentTrack?.id, "a", ending)
            try await Task.sleep(nanoseconds: 1_500_000_000)  // past the seek
            let now = NowPlayingInfoBuilder.elapsedSeconds(vlcTimeMs: service.mediaPlayer.time.intValue)
            XCTAssertTrue((place - 0.5)...(place + 4) ~= now, "goes on from \(place), not \(now), \(ending)")
            if ending == "none" { try await post(.ended) }  // rebalances the counts
        }
    }

    // MARK: beads_mobilemusic-ri7v: a call or Siri during a book

    func testACallPausesABookAndSavesItsPlace() async throws {
        try await playBook([], at: 2)
        try await post(.began)
        XCTAssertFalse(service.isActiveSession, "paused")
        let place = service.audiobookGlobalTime
        XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, place, accuracy: 0.01, "saved")
        try await assertSilent(for: 1.5)
        XCTAssertEqual(service.audiobookCurrentGlobalTime, place, accuracy: 0.01, "the place doesn't move on")

        try await post(.ended)  // iOS says not to go on
        try await assertSilent(for: 1)
        XCTAssertEqual(service.audiobookGlobalTime, place, accuracy: 0.01)

        try await post(.began)  // paused already: the end of this one doesn't start it
        try await post(.ended, shouldResume: true)
        try await assertSilent(for: 1)

        service.resume()
        try await waitForSound()
        try await post(.began)
        let second = service.audiobookGlobalTime
        try await post(.began)  // a call from Siri posts several
        try await assertSilent(for: 1)
        try await post(.ended, shouldResume: true)
        try await waitForSound()
        try await waitForPlace(from: second, accuracy: 1.5)
    }

    /// Siri ends but the call it started goes on: the book waits for the call's end (point 4).
    func testABookWaitsForTheCallSiriStarted() async throws {
        try await playBook([], at: 2)
        try await post(.began)  // Siri
        let place = service.audiobookGlobalTime
        service.sessionAvailableOverride = false  // the call has the session
        try await post(.ended, shouldResume: true)
        try await assertSilent(for: 1.5)
        XCTAssertEqual(service.audiobookGlobalTime, place, accuracy: 0.01)
        service.sessionAvailableOverride = nil
        try await post(.ended, shouldResume: true)  // the call
        try await waitForSound()
        try await waitForPlace(from: place, accuracy: 1.5)
    }

    /// beads_mobilemusic-via1: a song chosen while a call keeps the session from us is selected at once, never
    /// played unheard, and starts after the call instead of the station the call interrupted.
    func testASongChosenDuringACallStartsAfterIt() async throws {
        try await playRadio()
        service.sessionAvailableOverride = false
        try await post(.began)
        server.forgetRequests()
        let api = NavidromeAPI(host: host, username: "u", password: "p")
        service.setQueue([makeTrack(id: "a", title: "A"), makeTrack(id: "b", title: "B")], startIndex: 0, via: api)
        XCTAssertEqual(service.currentTrack?.id, "a", "selected at once")
        XCTAssertTrue(service.startsAfterCall)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "Starts after your call")
        try await assertSilent(for: 1.5)
        XCTAssertEqual(trackRequests, 0, "not opened during the call")
        service.sessionAvailableOverride = nil
        try await post(.ended, shouldResume: true)
        try await waitForSound()
        XCTAssertEqual(service.currentTrack?.id, "a")
        XCTAssertNil(service.currentChannel)
    }

    /// Next and previous during a call are choices too: the track starts after the call.
    func testASkipDuringACallStartsAfterIt() async throws {
        try await playTracks()
        for (skip, track) in [("next", "b"), ("previous", "a")] {
            service.sessionAvailableOverride = false
            try await post(.began)
            if skip == "next" { service.playNextInQueue() } else { service.playPreviousInQueue() }
            XCTAssertEqual(service.currentTrack?.id, track, skip)
            XCTAssertTrue(service.startsAfterCall, skip)
            try await assertSilent(for: 1, skip)
            service.sessionAvailableOverride = nil
            try await post(.ended, shouldResume: true)
            try await waitForSound()
            XCTAssertEqual(service.currentTrack?.id, track, skip)
        }
    }

    /// A book chosen during a VoIP call, which would leave us the session: it waits, keeping its place.
    func testABookChosenDuringACallOpensAtItsPlaceAfterIt() async throws {
        service.callActiveOverride = true
        let auth = AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: "pid",
                                      loadTokens: { _ in .init(accessToken: "t", refreshToken: "t") }, saveTokens: { _, _ in }, clearTokens: { _ in })
        service.playAudiobook(Audiobook(id: "x", libraryItemId: "x", libraryId: "L", title: "X", updatedAt: 0),
                              via: AudiobookshelfAPI(host: host, auth: auth), startGlobalTime: 20)
        try await wait { service.audiobookSession?.book.id == "x" }
        XCTAssertTrue(service.startsAfterCall)
        try await assertSilent(for: 1.5)
        XCTAssertFalse(server.requests.contains { $0.path.hasPrefix("/file") }, "not opened during the call")
        XCTAssertEqual(service.audiobookCurrentGlobalTime, 20, accuracy: 0.01)
        service.callActiveOverride = false
        try await waitForSound()
        try await waitForPlace(from: 20, accuracy: 1.5)
    }

    func testACallDuringTheSleepTimerKeepsItsTime() async throws {
        try await playBook([], at: 2)
        // The timer's clock is the sound heard. Held from the choice to the
        // call, or a slow machine plays on through a hang and uses it all up
        // before the call (beads_mobilemusic-de4r).
        speaker.allowance = 0
        countDown(5)
        XCTAssertTrue(service.isPlaying, "the call comes during the book")
        try await post(.began)
        speaker.allowance = nil
        service.sleepTimer.tick()
        let left = remaining
        XCTAssertEqual(left, 5, accuracy: 0.001, "nothing was heard before the call")
        try await assertSilent(for: 4)
        XCTAssertEqual(remaining, left, accuracy: 0.001, "the call is not slept through")
        // The fire, and what was heard on the way to it, show that the book
        // played on after the call.
        speaker.clear()
        try await post(.ended, shouldResume: true)
        try await waitForFire(left + 8)
        XCTAssertGreaterThan(speaker.seconds, left / 2, "the book plays on after the call, to the end of its time")
    }

    /// The call lasts longer than what is left of the chapter.
    func testACallOverTheEndOfAChapter() async throws {
        // The menu's own option: the end of the chapter the place is in. Play after
        // the call reopens the file and aims the timer at that chapter again, so a
        // later one would become this one (beads_mobilemusic-okv7). The chapter is
        // long: libVLC plays on through a hang on a slow machine, before the timer
        // is chosen or before the call's pause gets its turn (beads_mobilemusic-de4r).
        try await playBook([11, length])
        let option = try XCTUnwrap(service.endOfItemSleepOption?.timer)
        guard case .endOfChapter(let end) = option else { return XCTFail("\(option)") }
        XCTAssertEqual(end, 11)
        XCTAssertLessThan(service.audiobookCurrentGlobalTime + 5, end, "a hang of more than 6 s before the choice")
        service.sleepTimer.choose(option)
        try await post(.began)
        let place = service.audiobookGlobalTime
        XCTAssertLessThan(place, end)
        // A second longer than the rest of the chapter.
        try await assertSilent(for: end - place + 1)
        XCTAssertEqual(timer, .endOfChapter(end: end), "the chapter isn't over")
        XCTAssertEqual(service.audiobookCurrentGlobalTime, place, accuracy: 0.01)
        try await post(.ended, shouldResume: true)
        try await waitForFire(end - place + 8)
        XCTAssertEqual(service.audiobookGlobalTime, end)
    }

    // MARK: beads_mobilemusic-sn6g: a song is moved to its place a second after it starts

    func testAPauseBeforeTheSongIsAtItsPlaceKeepsThePlace() async throws {
        try await playTracks()
        service.seek(to: 6)
        try await waitForSound()
        service.pause()
        let place = service.trackElapsed
        XCTAssertGreaterThanOrEqual(place, 6)
        service.resume()  // starts at 0, and is moved there a second later
        try await Task.sleep(nanoseconds: 300_000_000)
        service.pause()
        XCTAssertEqual(service.trackElapsed, place, accuracy: 0.3)
        speaker.clear()
        service.resume()
        try await wait { service.isPlaying && service.trackElapsed > place + 0.3 }
        XCTAssertLessThan(service.trackElapsed, place + speaker.seconds + 2)

        service.pause()
        let again = service.trackElapsed
        service.resume()
        countDown(0.2)
        try await waitForFire()
        XCTAssertEqual(service.trackElapsed, again, accuracy: 0.5, "the timer fired before the move")
    }

    func testAFinishedDownloadStartsOver() async throws {
        let store = NavidromeStore.shared
        let downloads = try XCTUnwrap(DownloadManager.resolveStoredPath("replay.mp3"))
        try? FileManager.default.createDirectory(at: downloads.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: downloads) }
        let api = AudiobookshelfAPI(host: host, auth: AudiobookshelfAuth(
            host: host, username: "u", password: "p", providerID: "pid",
            loadTokens: { _ in .init(accessToken: "t", refreshToken: "t") }, saveTokens: { _, _ in }, clearTokens: { _ in }))
        let book = Audiobook(id: "replay", libraryItemId: "replay", libraryId: "L", title: "Replay", updatedAt: 0)
        let episode = ABSEpisodeDTO(id: "e", title: "E", duration: length, pubDate: nil)
        let context = PodcastPlaybackContext(libraryItemId: "replay", showTitle: "S", episodes: [episode])
        let episodeID = AudiobookDownloadRecord.episodeRecordID(showID: "replay", episodeID: "e")
        for id in ["replay", episodeID] {
            try audio.write(to: downloads)  // deleting the record deletes it
            let file = AudiobookDownloadFile(index: 0, ino: "1", startOffset: 0, duration: length, localPath: "replay.mp3")
            try store.upsert(audiobookDownload: AudiobookDownloadRecord(id: id, title: "R", status: .completed, files: [file], chapters: [], createdAt: 0, updatedAt: 0, accountID: "pid"))  // the playing account's copy (r1kr)
            defer { try? store.deleteAudiobookDownload(forBook: id, accountID: "pid") }
            func play(at start: Double?) throws {
                let download = try XCTUnwrap(DownloadManager.shared.downloadedBook(itemID: id, accountID: "pid"))
                if id == "replay" {
                    service.playDownloadedAudiobook(book, download: download, via: api, startGlobalTime: start)
                } else {
                    service.playDownloadedEpisode(episode, download: download, via: api, context: context, listPlace: start.map { ABSMediaProgressDTO(currentTime: $0) })
                }
            }
            try play(at: 12)
            try await waitForSound()
            // An episode's start is the server's saved place: 2 s from the end, it starts over (beads_mobilemusic-oe4u).
            if id != "replay" {
                XCTAssertLessThan(service.audiobookGlobalTime, 3)
                service.seekAudiobook(toGlobal: 12)
            }
            try await wait(12, "for the end") { service.audiobookSession == nil }
            try await wait(3, "for the saved place") { (try? store.audiobookDownload(forBook: id, accountID: "pid"))??.currentTime ?? 0 > 13 }
            try play(at: nil)
            try await waitForSound()
            XCTAssertLessThan(service.audiobookGlobalTime, 3)
            service.stopFromUser()
        }
    }

    /// Chosen just before the episode ends, and opened just after. One that
    /// can't be opened is then tried again, instead of the next episode, as on
    /// Android (beads_mobilemusic-afgv).
    func testAChoiceInTheLastMomentsWins() async throws {
        for item in ["slow", "broken"] {
            service.stopFromUser()
            service.error = nil
            try await playLastSeconds(ofEpisodeIn: "item")
            try await wait(12, "for the last moment") { service.hasPlayerEnded && VLCAudioCallbackBridge.bufferedFrames < 12_000 }
            let api = try XCTUnwrap(service.audiobookSession?.api)
            holdsBroken.withLock { $0 = true }
            defer { holdsBroken.withLock { $0 = false } }
            retryWaits = []
            service.playAudiobook(Audiobook(id: item, libraryItemId: item, libraryId: "L", title: "Chosen", updatedAt: 0), via: api)
            if item == "slow" {
                try await wait(5, "for the chosen book") { service.audiobookSession?.book.id == "slow" && service.isPlaying }
                try await Task.sleep(nanoseconds: 1_000_000_000)
                XCTAssertEqual(service.audiobookSession?.book.id, "slow")
            } else {
                let opens = { [unowned self] (id: String) in server.requests.filter { $0.path.contains("/\(id)/play") || $0.path.contains("/play/\(id)") }.count }
                try await wait(5, "for the end") { service.audiobookSession?.phase == .ended }
                holdsBroken.withLock { $0 = false }  // it fails after the end
                for index in 0...1 {
                    let run = try await dueTry("broken \(index)")
                    XCTAssertTrue(service.isBuffering, "\(index)")
                    XCTAssertNil(service.error, "\(index)")
                    XCTAssertEqual(service.audiobookSession?.book.id, "b", "\(index)")
                    XCTAssertEqual(service.audiobookGlobalTime, length, accuracy: 0.01, "\(index)")
                    XCTAssertEqual(opens("broken"), index + 1, "\(index)")
                    run()
                }
                XCTAssertEqual(retryWaits, [2, 4])
                XCTAssertEqual(opens("next"), 0)
            }
        }
    }

    /// The button says what a tap does.
    func testTheNextEpisodeOpensAsBuffering() async throws {
        try await playLastSeconds(ofEpisodeIn: "slow")
        var opened = 0
        let opens = { [unowned self] in server.requests.filter { $0.path.contains("/play") }.count }
        for way in ["by itself", "by Play"] {
            if way == "by Play" { service.resume() }
            try await wait(12, "for the next one to open, \(way)") { opens() > opened }
            opened = opens()
            service.syncState()
            XCTAssertTrue(service.isBuffering, way)
            service.togglePlayPause()
            XCTAssertFalse(service.isBuffering, way)
            try await assertSilent(for: 1.5, way)
            XCTAssertEqual(service.audiobookSession?.book.id, "b", way)
            XCTAssertEqual(service.audiobookGlobalTime, length, accuracy: 0.01, way)
        }
        service.togglePlayPause()
        try await waitForSound()
        XCTAssertEqual(service.audiobookSession?.book.id, "next")
    }

    func testSeekingBackRightAtTheEnd() async throws {
        for way in ["pause", "end"] {
            service.stopFromUser()
            try await playLastSeconds(ofEpisodeIn: "item")
            try await wait(12, "for the player to end, \(way)") { service.hasPlayerEnded }
            service.seekAudiobook(toGlobal: 5)
            if way == "pause" {
                service.pause()
                XCTAssertEqual(service.audiobookGlobalTime, 5, accuracy: 0.01)
                XCTAssertEqual(service.audiobookSession?.lastSyncedGlobalTime ?? 0, 5, accuracy: 0.01)
                try await assertSilent(for: 1)
                service.resume()
            } else {
                // The last sound runs out before the file is loaded again.
                VLCAudioCallbackBridge.flushBuffer()
                usleep(2_000_000)
                service.syncState()
            }
            try await waitForSound()
            XCTAssertEqual(service.audiobookSession?.book.id, "b", way)
            try await wait(12, "for the place, \(way)") { service.audiobookGlobalTime > 5.3 }
            XCTAssertLessThan(service.audiobookGlobalTime, 8 + speaker.seconds, way)
        }
    }

    func testTheEndOfAShowLeavesWhatIsPlayingNow() async throws {
        try await playPodcast(PodcastPlaybackContext(libraryItemId: "item", showTitle: "Show", episodes: []))
        service.audiobookFileEnded()
        service.lastTeardownTime = .distantPast
        service.play(channel: Channel(id: "live", name: "Live", streamURL: server.url("/live")))
        service.sleepTimer.choose(.minutes(5))
        try await waitForSound()
        XCTAssertNotEqual(timer, .off)
    }

    private func playPodcast(_ context: PodcastPlaybackContext) async throws {
        try openBook([], kind: .podcast(episodeId: "b", context: context), files: 1, path: "/file", item: context.libraryItemId)
        try await waitForSound()
    }

    /// The pill is below the controls: with large text it has to be scrolled to.
    func testNowPlayingScrollsWhenItDoesNotFit() async throws {
        try await playTracks()
        let view = NowPlayingView()
            .environmentObject(service).environmentObject(ProviderManager.shared)
            .environmentObject(SXMMetadataService.shared).environmentObject(SavedSongsManager.shared)
            .environmentObject(SettingsViewModel(audioPlayer: service))
            .dynamicTypeSize(.accessibility5)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        defer { window.isHidden = true }
        func scrollView(in view: UIView) -> UIScrollView? {
            if let found = view as? UIScrollView { return found }
            for child in view.subviews { if let found = scrollView(in: child) { return found } }
            return nil
        }
        try await wait(3, "for a layout that scrolls") {
            guard let scroll = scrollView(in: window) else { return false }
            return scroll.contentSize.height > scroll.bounds.height
        }
    }
}
#endif
