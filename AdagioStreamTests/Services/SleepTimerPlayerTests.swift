#if os(iOS)
import AVFoundation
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
    private let defaultsName = "sleep-timer-tests"

    override func setUp() async throws {
        LastPlayedItem.defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        service.stopFromUser()
        service.audiobookSession = nil
        service.retirePlayer()  // the old one's last state change may still come
        service.lastTeardownTime = .distantPast
        service.otherAudioPlayingOverride = false
        service.applyQueuePreferences(repeatMode: .off, shuffleEnabled: false)
        previousBuffer = service.bufferDuration
        service.updateBufferDuration(1)
        speaker = TestSpeaker()
        let audio = try Data(contentsOf: fixture)
        self.audio = audio
        server = LocalStreamServer { connection in
            guard connection.request.method == "GET" else { return _ = connection.head() }
            if connection.request.path.contains("live") {
                connection.head("200 OK", ["Content-Type: audio/mpeg"])
                connection.stream(audio + audio + audio, bytesPerSecond: 8000, burst: 2)
            } else {
                connection.reply(audio, type: "audio/mpeg")
            }
        }
    }

    override func tearDown() async throws {
        service.stopFromUser()
        service.releaseReconnectGuard()
        service.error = nil
        service.otherAudioPlayingOverride = nil
        service.applyQueuePreferences(repeatMode: .off, shuffleEnabled: false)
        service.updateBufferDuration(previousBuffer)
        speaker?.close()
        server?.stop()
        UserDefaults(suiteName: defaultsName)?.removePersistentDomain(forName: defaultsName)
        LastPlayedItem.defaults = .standard
    }

    // MARK: Helpers

    private var fixture: URL { Bundle(for: Self.self).url(forResource: "live-radio-fixture", withExtension: "mp3")! }
    private var host: URL { server.url("") }
    private var timer: SleepTimer { service.sleepTimer.timer }
    private var gain: Float { AudioOutput.shared.gain }
    private var trackRequests: Int { server.requests.filter { $0.path.contains("stream") }.count }

    private var remaining: TimeInterval {
        guard case .countdown(let left, _) = timer else { return -1 }
        return left
    }

    private func wait(_ timeout: TimeInterval = 8, _ what: String = "", line: UInt = #line, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), "timed out \(what); timer=\(timer) error=\(service.error ?? "none") player=\(service.mediaPlayer.state.rawValue) queued=\(VLCAudioCallbackBridge.bufferedFrames)", line: line)
    }

    private func waitForSound(line: UInt = #line) async throws {
        speaker.clear()
        try await wait(8, "for sound", line: line) { speaker.seconds > 0.3 && service.isPlaying }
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

    /// Two files of `length` seconds each.
    private func playBook(_ chapterEnds: [Double], gapBefore: Double = 0, kind: AudiobookSessionKind = .book, files: Int = 2,
                          at start: Double = 0, path: String? = nil, length: Double = 14.04, line: UInt = #line) async throws {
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
        let book = Audiobook(id: "b", libraryItemId: "sleep-test", libraryId: "L", title: "Book", updatedAt: 0)
        service.audiobookSession = AudiobookSession(
            book: book, sessionID: "", timeline: timeline, api: AudiobookshelfAPI(host: host, auth: auth),
            startFile: located.file, startGlobalTime: start, isOffline: true, kind: kind)
        service.currentAudiobook = book
        service.audiobookDuration = timeline.totalDuration
        service.audiobookGlobalTime = start
        service.currentChapter = timeline.chapter(at: start)
        speaker.clear()
        service.loadAudiobookFile(located.file, fileOffset: located.fileOffset)
        try await wait(line: line) { speaker.seconds > 0.3 && service.isPlaying }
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
        countDown(8)
        try await waitForSound()
        service.pause()
        service.sleepTimer.tick()
        let left = remaining
        XCTAssertGreaterThan(left, 5)
        try await assertSilent(for: 1)
        XCTAssertEqual(remaining, left, accuracy: 0.001)
        service.resume()
        try await waitForSound()
        XCTAssertEqual(gain, Float(remaining / 10), accuracy: 0.03, "goes on fading from there")
        XCTAssertLessThan(remaining, left)
        try await post(.began)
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
        XCTAssertEqual(elapsed, 6.5, accuracy: 1)
        try await assertSilent(for: 0.5)
        service.pause()
        XCTAssertEqual(service.trackElapsed, elapsed, accuracy: 0.05)
        service.resume()
        try await wait { service.isPlaying && service.trackElapsed > elapsed + 0.5 }
        XCTAssertLessThan(service.trackElapsed, elapsed + 3)

        try await playBook([length], at: 5)
        countDown(1)
        try await waitForFire()
        let position = service.audiobookGlobalTime
        XCTAssertEqual(position, 6.5, accuracy: 1)
        try await assertSilent(for: 0.5)
        service.pause()
        XCTAssertEqual(service.audiobookGlobalTime, position)
        XCTAssertEqual(service.audiobookCurrentGlobalTime, position, "what is synced")
        service.resume()
        try await wait { service.isPlaying && service.audiobookGlobalTime > position + 0.5 }
        XCTAssertLessThan(service.audiobookGlobalTime, position + 3)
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

    /// A long call has stopped the track, which is waiting to come back, when
    /// the car connects.
    func testStartupStationLeavesAnInterruptedTrackAlone() async throws {
        try await playTracks()
        try await post(.began)
        try await wait(4, "for the long-call stop") { !service.hasActivePlayback }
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
        try await wait(12, "for the next track") { service.currentTrack?.id == "b" }
        XCTAssertEqual(speaker.seconds, 5.04, accuracy: 0.15)
        speaker.clear()
        try await wait(12, "for the end") { !service.hasActivePlayback }
        XCTAssertEqual(speaker.seconds, 5.04, accuracy: 0.15)
    }

    func testBooksEpisodesAndDirectStationsAreHeardToTheEnd() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("clip.mp3")
        try clip.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let context = PodcastPlaybackContext(libraryItemId: "sleep-test", showTitle: "Show", episodes: [])
        for kind in [AudiobookSessionKind.book, .podcast(episodeId: "b", context: context)] {
            try await playBook([], kind: kind, files: 1, path: file.path, length: 5.04)
            try await wait(12, "for the end") { service.audiobookSession == nil }
            XCTAssertEqual(speaker.seconds, 5.04, accuracy: 0.15)
            service.stopFromUser()
        }
        let clip = self.clip
        server.stop()
        server = LocalStreamServer { $0.reply(clip, type: "audio/mpeg") }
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
        try await playBook([2.5, 8, length], files: 1)
        XCTAssertEqual(service.endOfItemSleepOption?.timer, .endOfChapter(end: 2.5))
        service.sleepTimer.choose(.endOfChapter(end: 2.5))
        service.seekAudiobook(toGlobal: 6)
        XCTAssertEqual(timer, .endOfChapter(end: 8))
        try await waitForSound()
        try await waitForFire()
        XCTAssertLessThan(speaker.seconds, 3.2)
        XCTAssertEqual(service.audiobookGlobalTime, 8)
        XCTAssertEqual(service.audiobookCurrentGlobalTime, 8)
        XCTAssertEqual(service.currentChapter?.title, "Chapter 3")
        try await assertSilent(for: 0.5)
        service.resume()
        try await wait { service.isPlaying && service.audiobookGlobalTime > 8.2 }
        XCTAssertLessThan(service.audiobookGlobalTime, 10)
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
        try await playRadio()
        XCTAssertEqual(timer, .off)
        XCTAssertEqual(service.toast, "Sleep timer turned off")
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
