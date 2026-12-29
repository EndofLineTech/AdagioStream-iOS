#if os(iOS)
import AVFoundation
import MediaPlayer
import os
import UIKit
import XCTest
@testable import AdagioStream

/// Time-shift state transitions on the real AudioPlayerService (spec §5), with
/// a local station, the real capture and libVLC. The audio engine is simulated
/// under XCTest (`AudioOutput`), `TestSpeaker` takes its place.
@MainActor
final class TimeShiftPlayerTests: XCTestCase {
    private let service = AudioPlayerService.shared
    private var speaker: TestSpeaker!
    private var server: LocalStreamServer!
    private var previousBuffer: TimeInterval = 8
    /// What the station does with each request, by number from 1.
    private var answer: (LocalStreamServer.Connection, Int) -> Void = { _, _ in }

    override func setUp() async throws {
        service.stopFromUser()
        service.audiobookSession = nil
        service.lastTeardownTime = .distantPast  // no debounce
        service.lastPathReconnectTime = .distantPast
        service.otherAudioPlayingOverride = false
        service.toast = nil  // one shows for 3 s: not into the next test
        previousBuffer = service.bufferDuration
        service.updateBufferDuration(1)
        speaker = TestSpeaker()
        let audio = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-radio-fixture", withExtension: "mp3")))
        answer = { connection, _ in
            connection.head("200 OK", ["Content-Type: audio/mpeg"])
            connection.stream(audio + audio + audio + audio, bytesPerSecond: 8000, burst: 2)
        }
        let lock = NSLock()
        var count = 0
        server = LocalStreamServer { [unowned self] connection in
            guard connection.request.method == "GET" else { return _ = connection.head() }
            let number = lock.withLock { count += 1; return count }
            answer(connection, number)
        }
    }

    override func tearDown() async throws {
        service.stopFromUser()
        service.releaseReconnectGuard()
        service.error = nil
        service.otherAudioPlayingOverride = nil
        service.sessionAvailableOverride = nil
        service.callActiveOverride = nil
        service.callClock = Date.init
        service.onSpeakerOverride = nil
        service.directStations = []
        service.updateBufferDuration(previousBuffer)
        speaker?.close()
        server?.stop()
    }

    // MARK: Helpers

    private var channel: Channel { Channel(id: "ts", name: "TS", streamURL: server.url("/live")) }
    private var audioRequests: Int { server.requests.filter { $0.method == "GET" }.count }

    private func wait(_ timeout: TimeInterval = 8, _ what: String = "", line: UInt = #line, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), "timed out \(what); status=\(service.statusText) error=\(service.error ?? "none")", line: line)
    }

    private func pass(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    /// New sound after now.
    private func waitForSound(_ timeout: TimeInterval = 8, line: UInt = #line) async throws {
        speaker.clear()
        try await wait(timeout, "for sound", line: line) { speaker.seconds > 0.3 }
    }

    private func playLive(line: UInt = #line) async throws {
        service.play(channel: channel)
        try await waitForSound(line: line)
        try await wait(line: line) { service.isPlaying }
    }

    /// Makes the current pause look `seconds` old.
    private func age(_ seconds: Double) {
        service.radioHold = .init(kind: service.radioHold!.kind, since: Date().addingTimeInterval(-seconds))
        service.refreshTimeShiftStatus()
    }

    private func audiobookSession() -> AudiobookSession {
        let host = URL(string: "http://127.0.0.1:1")!
        let auth = AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: "pid",
                                      loadTokens: { _ in nil }, saveTokens: { _, _ in }, clearTokens: { _ in })
        let api = AudiobookshelfAPI(host: host, auth: auth)
        let file = AudiobookTimeline.File(index: 0, startOffset: 0, duration: 100, contentPath: "/nothing.mp3")
        return AudiobookSession(book: Audiobook(id: "b", libraryItemId: "b", libraryId: "L", title: "Book", updatedAt: 0),
                                sessionID: "", timeline: AudiobookTimeline(files: [file]),
                                api: api, startFile: file, startGlobalTime: 0, isOffline: true)
    }

    private func postInterruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = false) async throws {
        let before = service.interruptionBeganCount + service.interruptionEndedCount
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if shouldResume { info[AVAudioSessionInterruptionOptionKey] = AVAudioSession.InterruptionOptions.shouldResume.rawValue }
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification,
                                        object: AVAudioSession.sharedInstance(), userInfo: info)
        try await wait(2, "for the interruption handler") { service.interruptionBeganCount + service.interruptionEndedCount != before }
    }

    // MARK: Pause and play

    func testPauseAndPlayKeepTheStationAndAddUp() async throws {
        try await playLive()
        let player = service.mediaPlayer
        service.pause()
        XCTAssertEqual(service.statusText, "Paused")
        XCTAssertFalse(service.isTimeShifted, "no LIVE until there is something to leave (E18)")
        XCTAssertNil(service.listeningStartDate, "paused time doesn't count as listening")
        age(45)
        XCTAssertEqual(service.statusText, "Paused · 0:45 saved")
        XCTAssertTrue(service.isTimeShifted)

        service.resume()
        XCTAssertEqual(service.statusText, "0:45 behind live")
        XCTAssertTrue(service.mediaPlayer === player, "un-paused, not reopened")
        XCTAssertNotNil(service.listeningStartDate)
        try await waitForSound()

        // Finding 8: pausing again while behind adds to the delay.
        service.pause()
        XCTAssertEqual(service.statusText, "Paused · 0:45 saved")
        age(30)
        XCTAssertEqual(service.statusText, "Paused · 1:15 saved")
        service.resume()
        XCTAssertEqual(service.statusText, "1:15 behind live")
        try await waitForSound()
        XCTAssertEqual(audioRequests, 1)

        service.skipToLive()
        XCTAssertNil(service.liveStream)
        XCTAssertFalse(service.isTimeShifted)
        XCTAssertEqual(service.currentChannel?.id, channel.id)
        try await waitForSound()
        XCTAssertEqual(service.radioDelay, 0)
        XCTAssertEqual(audioRequests, 2)
        XCTAssertEqual(server.maxOpen, 1)
    }

    /// parity-2lq: ICY sends a title only when the song changes, so back at
    /// live the last one the capture saw shows until the next.
    func testBackToLiveAndResumeShowTheLastTitleTheCaptureSaw() async throws {
        try await playLive()
        service.handleCapture(.title("A1 - T1"), streamID: service.liveStreamID)
        XCTAssertEqual(service.streamTitle, "T1")
        service.pause()
        service.handleCapture(.title("A2 - T2"), streamID: service.liveStreamID)  // aired while paused
        age(45)
        service.resume()
        XCTAssertNil(service.streamTitle, "behind live: unchanged")
        service.skipToLive()
        XCTAssertEqual(service.streamTitle, "T2")
        XCTAssertEqual(service.streamArtist, "A2")
        try await waitForSound()
        XCTAssertEqual(service.streamTitle, "T2", "kept until a new title arrives")

        // Resume that plays live (no saved audio).
        service.pause(bufferingRadio: false)
        service.resume()
        XCTAssertEqual(service.streamTitle, "T2")
        try await waitForSound()

        // Another channel never shows it, nor does the same one after Stop.
        service.play(channel: Channel(id: "ts2", name: "TS2", streamURL: server.url("/other")))
        XCTAssertNil(service.streamTitle)
        try await waitForSound()
        service.handleCapture(.title("A3 - T3"), streamID: service.liveStreamID)
        service.stopFromUser()
        service.play(channel: Channel(id: "ts2", name: "TS2", streamURL: server.url("/other")))
        XCTAssertNil(service.streamTitle)
    }

    /// parity-2lq: a title from the previous channel, late after a switch, is never kept.
    func testALateTitleFromThePreviousChannelIsNotKept() async throws {
        try await playLive()
        let oldID = service.liveStreamID
        let oldMedia = try XCTUnwrap(service.mediaPlayer.media)
        service.play(channel: Channel(id: "ts2", name: "TS2", streamURL: server.url("/other")))
        service.handleCapture(.title("Old - Song"), streamID: oldID)
        oldMedia.metaData.title = "Old song"
        service.mediaMetaDataDidChange(oldMedia)
        try await waitForSound()
        XCTAssertNil(service.streamTitle)
        service.pause(bufferingRadio: false)
        service.resume()
        XCTAssertNil(service.streamTitle)
    }

    /// parity-2lq: a blank title replaces the kept one; a short pause resumes with the newest.
    func testBlankTitleReplacesTheKeptOneAndAShortPauseShowsTheNewest() async throws {
        try await playLive()
        service.handleCapture(.title("A1 - T1"), streamID: service.liveStreamID)
        service.pause()
        service.handleCapture(.title("A2 - T2"), streamID: service.liveStreamID)  // aired while paused
        service.resume()  // under the minimum: back at live
        XCTAssertEqual(service.radioDelay, 0)
        XCTAssertEqual(service.streamTitle, "T2")
        XCTAssertEqual(service.streamArtist, "A2")
        service.pause()
        service.handleCapture(.title(""), streamID: service.liveStreamID)
        service.resume()
        XCTAssertNil(service.streamTitle)
        XCTAssertNil(service.streamArtist)
    }

    func testPausingTwiceKeepsTheBuffer() async throws {
        try await playLive()
        service.pause()
        age(45)
        let stream = service.liveStream
        service.pause()
        XCTAssertTrue(service.liveStream === stream)
        XCTAssertEqual(service.statusText, "Paused · 0:45 saved")
    }

    /// AC21: the sleep timer's way in, and it drops what an earlier pause kept.
    func testPauseWithoutBuffering() async throws {
        try await playLive()
        service.pause()
        age(45)
        service.pause(bufferingRadio: false)
        XCTAssertNil(service.liveStream)
        XCTAssertEqual(service.statusText, "Paused")
        XCTAssertFalse(service.isTimeShifted)
        service.resume()
        try await waitForSound()
        XCTAssertEqual(service.radioDelay, 0)
    }

    func testPauseBeforeAnySoundIsAPlainPause() async throws {
        service.play(channel: channel)
        service.pause()
        XCTAssertNil(service.liveStream)
        XCTAssertEqual(service.statusText, "Paused")
        try await pass(1)
        XCTAssertFalse(service.isPlaying)
        XCTAssertEqual(service.radioHold?.kind, .paused, "a late start doesn't bring it back")
        service.resume()
        try await waitForSound()
    }

    /// Finding 6: the space is freed, not only forgotten.
    func testIdleLimitDropsTheBuffer() async throws {
        try await playLive()
        service.pause()
        age(45)
        let store = try XCTUnwrap(service.liveStream?.store)
        service.tickHold(now: Date().addingTimeInterval(15 * 60))
        XCTAssertNil(service.liveStream)
        XCTAssertEqual(store.allocatedBytes, 0)
        XCTAssertEqual(service.statusText, "Paused")
        XCTAssertFalse(service.isTimeShifted)
        XCTAssertFalse(service.resumeFromBuffer(), "next play is live")
        try await wait { !server.requests.isEmpty && server.maxOpen == 1 }
    }

    /// E7, E14, AC13, AC18.
    func testSwitchingAndStoppingDiscardTheBuffer() async throws {
        try await playLive()
        service.pause()
        age(30)
        service.play(channel: Channel(id: "ts2", name: "TS2", streamURL: server.url("/other")))
        XCTAssertNil(service.radioHold)
        XCTAssertFalse(service.isTimeShifted)
        try await waitForSound()
        service.pause()
        age(30)
        service.stopAndClearInterruption()
        XCTAssertNil(service.liveStream)
        XCTAssertNil(service.radioHold)
        XCTAssertFalse(service.isTimeShifted)
        XCTAssertEqual(server.maxOpen, 1)
    }

    // MARK: Direct path

    func testSettingOffPlaysDirectly() async throws {
        // syncState takes libVLC's initial .stopped for a failure when data is
        // already there; a real server never answers that fast.
        let live = answer
        answer = { usleep(300_000); live($0, $1) }
        let previous = service.settingsViewModel
        let settings = SettingsViewModel(audioPlayer: service, providerManager: .shared, settingsFilename: "unused.json", automaticallyLoad: false)
        await settings.loadSettings()
        service.updateBufferDuration(1)
        settings.settings.saveAudioWhenPaused = false
        defer { service.settingsViewModel = previous }
        try await playLive()
        XCTAssertNil(service.liveStream)
        XCTAssertEqual(server.requests.last?.headers["user-agent"]?.hasPrefix("AdagioStream/1.0"), true)
        service.pause()
        age(45)
        XCTAssertEqual(service.statusText, "Paused")
        XCTAssertFalse(service.isTimeShifted)
        service.resume()
        try await waitForSound()
        XCTAssertEqual(service.radioDelay, 0)
    }

    /// CarPlay can launch the app without its settings view model, and a station
    /// can start before that has loaded: the saved setting counts.
    func testOffSwitchCountsWithoutLoadedSettings() async throws {
        let previous = service.settingsViewModel
        let file = Constants.StorageKeys.settings
        let saved = try? await PersistenceService.shared.load(from: file) as AppSettings
        var off = saved ?? AppSettings.default
        off.saveAudioWhenPaused = false
        try await PersistenceService.shared.save(off, to: file)
        service.settingsViewModel = nil
        let withoutModel = service.usesBufferedPath(channel.streamURL)
        let loading = SettingsViewModel(audioPlayer: service, providerManager: .shared, settingsFilename: file, automaticallyLoad: false)
        let whileLoading = service.usesBufferedPath(channel.streamURL)
        withExtendedLifetime(loading) {}
        service.settingsViewModel = previous
        if let saved { try await PersistenceService.shared.save(saved, to: file) } else { await PersistenceService.shared.delete(file) }
        XCTAssertFalse(withoutModel)
        XCTAssertFalse(whileLoading)
    }

    /// The late end of one station's hand-over must not open it under the next.
    func testLateHandOverDoesNotReplaceTheNextStation() async throws {
        try await playLive()
        let next = server.url("/next")
        service.handleCapture(.direct("test"), streamID: service.liveStreamID)
        service.openDirect(next, bufferSeconds: 1)
        try await pass(1)
        XCTAssertEqual(service.mediaPlayer.media?.url, next)
    }

    /// A station we can't buffer plays as before, and is remembered.
    func testUnsupportedStationIsHandedToThePlayer() async throws {
        let audio = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-radio-fixture", withExtension: "mp3")))
        answer = { $0.reply(audio, type: $1 == 1 ? "audio/ogg" : "audio/mpeg") }
        service.play(channel: channel)
        try await waitForSound(12)
        XCTAssertNil(service.liveStream)
        XCTAssertTrue(service.directStations.contains(channel.streamURL))
        XCTAssertNil(service.error)
        XCTAssertEqual(server.maxOpen, 1)
    }

    /// A fresh player still reports .stopped. Not a station that ended.
    func testAStateUpdateRightAfterAPlayerStartsChangesNothing() async throws {
        service.play(channel: channel)
        try await wait { service.liveStream?.pipe != nil }
        service.syncState()
        service.syncState()
        XCTAssertNotNil(service.liveStream)
        XCTAssertNil(service.probeStartTime)
        try await waitForSound()
        XCTAssertEqual(server.requests.count, 1)
    }

    /// A fresh player reports .stopped until it opens, also when the data of a
    /// fast server is already there.
    func testAVeryFastServerOnTheDirectPath() async throws {
        service.directStations = [channel.streamURL]
        for round in 0..<8 {
            service.lastTeardownTime = .distantPast
            service.play(channel: channel)
            for _ in 0..<30 {
                service.syncState()
                try await pass(0.01)
            }
            XCTAssertNil(service.error, "round \(round)")
            XCTAssertTrue(service.isActiveSession, "round \(round)")
            service.stopFromUser()
        }
    }

    /// Only a number for the next start: what is opening goes on as it was.
    func testChangingTheBufferWhileBufferingChangesNothing() async throws {
        for direct in [false, true] {
            service.lastTeardownTime = .distantPast
            service.directStations = direct ? [channel.streamURL] : []
            service.updateBufferDuration(2)
            service.play(channel: channel)
            for seconds in [3.0, 9, 15, 4] {
                service.updateBufferDuration(seconds)
                try await pass(0.1)
            }
            let before = audioRequests
            try await waitForSound()
            XCTAssertEqual(audioRequests, before)
            service.stopFromUser()
        }
    }

    /// The fixture has 8000 bytes a second.
    func testBitrateIsInKilobits() async throws {
        try await playLive()
        // Steady, as the first burst is faster. In kilobytes it would be 8.
        var since = Date()
        try await wait(30, "for a steady bitrate") {
            if !(32...128).contains(service.streamBitrateKbps) { since = Date() }
            return Date().timeIntervalSince(since) > 2
        }
        XCTAssertTrue(service.statusText.hasSuffix(" kbps"), service.statusText)
    }

    /// A short guide that arrives after tuning, with nothing else to refresh
    /// the lock screen.
    func testLateGuideReachesTheLockScreen() async throws {
        let manager = ProviderManager.shared
        let saved = manager.providers
        let account = Provider(id: UUID(), name: "P", type: .xtreamCodes(host: server.url(""), username: "u", password: "p"))
        manager.providers = saved + [account]
        defer {
            manager.removeEPG(for: account.id)
            manager.providers = saved
        }
        service.play(channel: Channel(id: "guide", name: "Guide", streamURL: server.url("/live"), epgChannelID: "ch", providerID: account.id))
        try await waitForSound()
        service.pause(bufferingRadio: false)
        try await pass(1)  // nothing refreshes it by itself any more
        func title() -> String? { MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String }
        XCTAssertEqual(title(), "Guide")
        let now = EPGEntry(channelID: "ch", title: "On air", start: Date().addingTimeInterval(-60), end: Date().addingTimeInterval(600))
        manager.setShortEPG([now], epgKey: "ch", for: account)
        try await wait(8, "for the title") { title() == "On air" }

        // Another station's guide isn't a reason to publish anything.
        MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] = "untouched"
        manager.setShortEPG([now], epgKey: "other", for: account)
        try await pass(0.3)
        XCTAssertEqual(title(), "untouched")
    }

    /// An audiobook opens over the network. Whatever is chosen meanwhile wins.
    func testABookThatOpensLateDoesNotReplaceRadio() async throws {
        let live = answer
        let json = #"{"id":"s","playMethod":0,"currentTime":0,"audioTracks":[{"index":0,"startOffset":0,"duration":14,"contentUrl":"/book.mp3"}]}"#
        server.stop()
        server = LocalStreamServer { connection in
            if connection.request.path.hasSuffix("/play") || connection.request.path.contains("/play/") {
                usleep(800_000)
                connection.reply(Data(json.utf8), type: "application/json")
            } else if connection.request.method == "GET", !connection.request.path.contains("/api/") {
                live(connection, 1)
            } else {
                connection.head()
            }
        }
        let auth = AudiobookshelfAuth(host: server.url(""), username: "u", password: "p", providerID: "pid",
                                      loadTokens: { _ in .init(accessToken: "t", refreshToken: "t") }, saveTokens: { _, _ in }, clearTokens: { _ in })
        let api = AudiobookshelfAPI(host: server.url(""), auth: auth)
        let book = Audiobook(id: "late", libraryItemId: "late", libraryId: "L", title: "Late", updatedAt: 0)
        let episode = ABSEpisodeDTO(id: "e", title: "E", duration: nil, pubDate: "Mon, 01 Jun 2026 08:00:00 GMT")
        let following = ABSEpisodeDTO(id: "f", title: "F", duration: nil, pubDate: "Tue, 02 Jun 2026 08:00:00 GMT")
        let context = PodcastPlaybackContext(libraryItemId: "late", showTitle: "S", episodes: [episode, following])
        let savedDefaults = LastPlayedItem.defaults
        LastPlayedItem.defaults = try XCTUnwrap(UserDefaults(suiteName: "late-book"))
        defer { LastPlayedItem.defaults = savedDefaults }
        let opens: [() -> Void] = [{ self.service.playAudiobook(book, via: api) }, { self.service.playPodcastEpisode(episode, via: api, context: context) }]
        for open in opens {
            let closed = { self.server.requests.filter { $0.path.hasSuffix("/close") }.count }
            let before = closed()
            open()
            try await pass(0.2)
            service.lastTeardownTime = .distantPast
            service.play(channel: channel)
            try await pass(1.5)
            XCTAssertNil(service.audiobookSession)
            XCTAssertEqual(service.currentChannel?.id, channel.id)
            try await waitForSound()
            try await wait(3, "for the unused session to close") { closed() == before + 1 }
            service.stopFromUser()

            // Stopped meanwhile: nothing starts. Then it opens as usual.
            open()
            try await pass(0.2)
            service.stopFromUser()
            try await pass(1.5)
            XCTAssertNil(service.audiobookSession)
            XCTAssertFalse(service.hasActivePlayback)
            try await wait(3) { closed() == before + 2 }
            open()
            try await wait { service.audiobookSession != nil && service.isPlaying }
            service.stopFromUser()
            try await wait(3) { closed() == before + 3 }
        }

        // However often its end is noticed, the next episode opens once.
        opens[1]()
        try await wait { service.audiobookSession != nil && service.isPlaying }
        let plays = { self.server.requests.filter { $0.path.contains("/play") }.count }
        let before = plays()
        for _ in 0..<30 where service.audiobookSession?.book.id == "e" {
            service.audiobookFileEnded()
            try await pass(0.1)
        }
        XCTAssertEqual(service.audiobookSession?.book.id, "f")
        XCTAssertEqual(plays(), before + 1)
    }

    // MARK: Interruptions

    /// A call that arrives before the station has been heard: silent during the
    /// call, live afterwards.
    func testCallWhileConnecting() async throws {
        enum Phase: CaseIterable { case debounce, buffered, retrying, direct }
        let live = answer
        for phase in Phase.allCases {
            let hasCall = OSAllocatedUnfairLock(initialState: false)
            service.lastTeardownTime = phase == .debounce ? Date() : .distantPast
            service.directStations = phase == .direct ? [channel.streamURL] : []
            let before = audioRequests
            answer = { connection, number in
                if phase == .retrying, number == before + 1 { return _ = connection.head("503 Busy") }
                // No station answers before the call is there, however slow the machine is.
                for _ in 0..<500 where !hasCall.withLock({ $0 }) { usleep(20_000) }
                live(connection, number)
            }
            service.play(channel: channel)
            switch phase {
            case .debounce: XCTAssertFalse(service.isActiveSession)
            case .retrying: try await wait { service.probeStartTime != nil || audioRequests > before + 1 }
            case .buffered, .direct: try await wait { audioRequests > before }
            }
            try await postInterruption(.began)
            hasCall.withLock { $0 = true }
            if phase == .direct {
                // The player rides out its cache first. iOS has stopped our output.
                try await wait(3, "for the hold") { service.radioHold != nil }
            }
            XCTAssertEqual(service.radioHold?.kind, .interrupted, "\(phase)")
            XCTAssertEqual(service.statusText, "Paused", "\(phase)")
            XCTAssertFalse(service.isBuffering, "\(phase)")
            let during = audioRequests
            speaker.clear()
            try await pass(2.5)
            XCTAssertEqual(speaker.seconds, 0, "\(phase)")
            XCTAssertEqual(audioRequests, during, "\(phase)")
            try await postInterruption(.ended, shouldResume: true)
            try await waitForSound()
            XCTAssertEqual(service.radioDelay, 0, "\(phase)")
            XCTAssertNil(service.interruptedSource, "\(phase)")
            service.stopFromUser()
        }
    }

    func testOnlyACallOrSiriRefusesPlay() {
        let codes: [(AVAudioSession.ErrorCode, Bool)] = [
            (.insufficientPriority, true), (.siriIsRecording, true), (.cannotInterruptOthers, false), (.isBusy, false),
            (.cannotStartPlaying, false), (.mediaServicesFailed, false), (.unspecified, false)]
        for (code, refuses) in codes {
            let error = NSError(domain: NSOSStatusErrorDomain, code: code.rawValue)
            XCTAssertEqual(AudioPlayerService.refusesPlay(error), refuses, "\(code.rawValue)")
        }
        XCTAssertFalse(AudioPlayerService.refusesPlay(URLError(.unknown)))
    }

    /// iOS doesn't give the session to anyone else during a call.
    func testPlayAndLiveDuringACallKeepTheBuffer() async throws {
        try await playLive()
        try await postInterruption(.began)
        age(20)
        let stream = try XCTUnwrap(service.liveStream)
        let tries: [() -> Void] = [{ self.service.resume() }, { self.service.skipToLive() }]
        service.sessionAvailableOverride = false
        for attempt in tries {
            attempt()
            XCTAssertEqual(service.radioHold?.kind, .interrupted)
            XCTAssertTrue(service.liveStream === stream)
            XCTAssertNotNil(service.interruptedSource)
            XCTAssertTrue(service.isTimeShifted)
            XCTAssertFalse(service.isPlaying)
        }
        service.play(channel: channel)  // chosen again: from its saved audio after the call (via1)
        XCTAssertTrue(service.liveStream === stream)
        XCTAssertTrue(service.startsAfterCall)
        XCTAssertFalse(service.isPlaying)
        speaker.clear()
        try await pass(0.5)
        XCTAssertEqual(speaker.seconds, 0)
        // Over, but another app is still playing: the resume keeps waiting.
        service.otherAudioPlayingOverride = true
        try await postInterruption(.ended, shouldResume: true)
        try await pass(0.8)
        service.resume()
        XCTAssertNotNil(service.radioHold)
        service.sessionAvailableOverride = nil
        service.otherAudioPlayingOverride = false
        try await waitForSound()
        XCTAssertGreaterThan(service.radioDelay, 20)
        XCTAssertEqual(audioRequests, 1)
    }

    /// The same before a direct station has used up its cache.
    func testPlayDuringACallOnADirectStation() async throws {
        service.updateBufferDuration(3)
        try await playDirect()
        try await postInterruption(.began)
        service.sessionAvailableOverride = false
        AudioOutput.shared.stop()  // what iOS does
        service.play(channel: channel)  // chosen: it has no saved audio, and plays live after the call (via1)
        XCTAssertTrue(service.startsAfterCall)
        XCTAssertFalse(service.isActiveSession, "stopped, not riding out the call")
        service.sessionAvailableOverride = nil
        try await postInterruption(.ended)
        try await waitForSound()
        XCTAssertFalse(service.startsAfterCall)
    }

    // MARK: A choice during a call (beads_mobilemusic-via1)

    private var other: Channel { Channel(id: "other", name: "Other", streamURL: server.url("/other")) }

    /// A phone call: CallKit lists it, and iOS keeps the session from us.
    private func callBegins() async throws {
        service.callActiveOverride = true
        service.sessionAvailableOverride = false
        try await postInterruption(.began)
        speaker.clear()
    }

    private func callEnds() async throws {
        service.callActiveOverride = false
        service.sessionAvailableOverride = nil
        try await postInterruption(.ended, shouldResume: true)
    }

    /// Another station is selected at once, silent, and starts after the call instead of the interrupted one.
    func testAStationChosenDuringACallStartsAfterIt() async throws {
        try await playLive()
        try await callBegins()
        let saved = try XCTUnwrap(service.liveStream)
        server.forgetRequests()
        service.play(channel: other)
        XCTAssertEqual(service.currentChannel?.id, "other", "selected at once")
        XCTAssertTrue(service.startsAfterCall)
        XCTAssertFalse(service.buttonPauses, "a held choice shows Play, also before the debounce is over")
        XCTAssertFalse(service.isTimeShifted, "the saved audio is not the chosen station's")
        try await pass(2)
        XCTAssertEqual(speaker.seconds, 0)
        XCTAssertTrue(server.requests.isEmpty, "not opened during the call")
        try await callEnds()
        try await waitForSound()
        XCTAssertEqual(service.currentChannel?.id, "other")
        XCTAssertEqual(server.requests.filter { $0.method == "GET" }.map(\.path), ["/other"])
        XCTAssertFalse(service.startsAfterCall)
        XCTAssertTrue(saved.store.snapshot.finished, "the set-aside capture is closed")
    }

    /// The interrupted station's saved audio is kept until the choice starts: chosen again, it goes on from there.
    func testTheInterruptedStationChosenAgainDuringACallGoesOnFromItsSavedAudio() async throws {
        try await playLive()
        try await callBegins()
        age(20)
        service.play(channel: other)
        service.play(channel: channel)
        XCTAssertTrue(service.startsAfterCall)
        try await pass(2)
        XCTAssertEqual(speaker.seconds, 0)
        try await callEnds()
        try await waitForSound()
        XCTAssertGreaterThan(service.radioDelay, 20)
        XCTAssertEqual(audioRequests, 1, "neither the other station nor live was opened")
    }

    /// Only the last choice starts after the call. Pause or Stop cancels it.
    func testOnlyTheLastChoiceStartsAfterTheCallAndPauseOrStopCancelsIt() async throws {
        for cancel in ["nothing", "pause", "stop"] {
            service.stopFromUser()
            service.lastTeardownTime = .distantPast
            try await playLive()
            try await callBegins()
            server.forgetRequests()
            service.play(channel: Channel(id: "b", name: "B", streamURL: server.url("/b")))
            service.play(channel: Channel(id: "c", name: "C", streamURL: server.url("/c")))
            if cancel == "pause" { service.pause() }
            if cancel == "stop" { service.stopFromUser() }
            XCTAssertEqual(service.startsAfterCall, cancel == "nothing", cancel)
            try await callEnds()
            if cancel == "nothing" {
                try await waitForSound()
                XCTAssertEqual(server.requests.filter { $0.method == "GET" }.map(\.path), ["/c"])
            } else {
                try await pass(2.5)
                XCTAssertEqual(speaker.seconds, 0, cancel)
                XCTAssertTrue(server.requests.isEmpty, cancel)
            }
        }
    }

    /// A headset, the car, the lock screen: their Play starts nothing in a call, nor after it. The app's
    /// Play does, once iOS lets it: not during a phone call, during a VoIP call that leaves us the session.
    func testOnlyTheAppsPlayStartsAnythingDuringACall() async throws {
        try await playLive()
        service.pause()
        try await callBegins()
        service.resume()  // the lock screen, Control Center, the car
        try await pass(0.6)
        service.togglePlayPause()  // a headset
        try await pass(0.6)
        service.togglePlayPause(fromApp: true)  // iOS refuses it
        try await pass(1)
        XCTAssertEqual(speaker.seconds, 0)
        XCTAssertEqual(service.radioHold?.kind, .paused)
        XCTAssertFalse(service.startsAfterCall)
        try await callEnds()
        speaker.clear()
        try await pass(2.5)
        XCTAssertEqual(speaker.seconds, 0, "nor after it")

        service.callActiveOverride = true  // VoIP
        service.togglePlayPause()
        try await pass(1)
        XCTAssertEqual(speaker.seconds, 0, "not the headset's")
        service.togglePlayPause(fromApp: true)
        try await waitForSound()
        try await pass(0.6)
        service.togglePlayPause(fromApp: true)
        XCTAssertNil(service.callWatch, "nothing waits for the call's end after a pause")
        service.callActiveOverride = false
    }

    /// Set aside for a choice during a call, the held station's queued audio is dropped before its
    /// hold ends: nothing of it may come out while the choice waits (CI #96 heard 12 ms of it).
    func testSettingTheSavedAudioAsideLetsNoneOfItOut() async throws {
        try await playLive()
        try await callBegins()
        XCTAssertGreaterThan(VLCAudioCallbackBridge.bufferedFrames, 0, "held audio waits in the ring")
        service.startsAfterCall = true
        service.setAsideSavedAudio()
        XCTAssertNil(service.radioHold)
        XCTAssertEqual(VLCAudioCallbackBridge.bufferedFrames, 0, "nothing queued behind the open output")
        service.stop()
    }

    /// LIVE during a VoIP call that leaves us the session keeps the saved audio, as during any call.
    func testLiveDuringAVoIPCallKeepsTheSavedAudio() async throws {
        try await playLive()
        service.pause()
        age(20)
        let stream = try XCTUnwrap(service.liveStream)
        service.callActiveOverride = true
        service.skipToLive()
        XCTAssertTrue(service.liveStream === stream)
        XCTAssertNotNil(service.radioHold)
        XCTAssertEqual(audioRequests, 1)
    }

    /// Suspended through the call, the app wakes when opened, or with a late `.ended` (not trusted, PO).
    /// Noticed more than 5 minutes after the call was last seen, the choice is forgotten: selected, paused, no label.
    func testAChoiceStartsWhenTheAppWakesAfterTheCallButNotLongAfter() async throws {
        for way in ["ended after a long call", "opened soon", "opened late"] {
            service.stopFromUser()
            service.lastTeardownTime = .distantPast
            var clock = Date()
            service.callClock = { clock }
            try await playLive()
            try await callBegins()
            service.play(channel: other)
            try await pass(2)  // past the debounce: held
            service.callWatch?.invalidate()  // suspended: nothing polls
            service.callActiveOverride = false
            service.sessionAvailableOverride = nil
            switch way {
            case "ended after a long call":
                clock += 7_200
                try await postInterruption(.ended, shouldResume: true)
            case "opened soon":
                clock += 60
                NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            default:
                clock += 301
                NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            }
            if way != "opened soon" {
                try await pass(2)
                XCTAssertEqual(speaker.seconds, 0, way)
                XCTAssertFalse(service.startsAfterCall, way)
                XCTAssertEqual(service.currentChannel?.id, "other", way)
                XCTAssertFalse(service.buttonPauses, way)
            } else {
                try await waitForSound()
                XCTAssertEqual(service.currentChannel?.id, "other", way)
            }
        }
    }

    /// Unplugged to the phone during a call: the held choice is cancelled, as by a pause (#93).
    func testUnpluggingDuringACallCancelsTheHeldChoice() async throws {
        try await playLive()
        try await callBegins()
        service.play(channel: other)
        XCTAssertTrue(service.startsAfterCall)
        service.onSpeakerOverride = true
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), userInfo: [
            AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        try await pass(0.3)
        XCTAssertFalse(service.startsAfterCall)
        try await callEnds()
        speaker.clear()
        try await pass(2.5)
        XCTAssertEqual(speaker.seconds, 0)
        XCTAssertEqual(service.currentChannel?.id, "other", "still selected")
    }

    /// The call is over but not yet noticed: choosing the interrupted station goes on from its saved audio.
    func testTheInterruptedStationChosenJustAfterTheCallGoesOnFromItsSavedAudio() async throws {
        try await playLive()
        try await callBegins()
        age(20)
        service.play(channel: other)
        service.callWatch?.invalidate()  // not noticed yet
        service.callActiveOverride = false
        service.sessionAvailableOverride = nil
        service.play(channel: channel)
        try await waitForSound()
        XCTAssertGreaterThan(service.radioDelay, 20)
        XCTAssertEqual(audioRequests, 1)
    }

    /// The app's Play during a VoIP call starts the choice: the interrupted station's capture closes then.
    func testTheSetAsideCaptureClosesWhenTheOtherChoiceStarts() async throws {
        try await playLive()
        service.callActiveOverride = true  // VoIP: iOS would give us the session
        try await postInterruption(.began)
        let saved = try XCTUnwrap(service.liveStream)
        service.play(channel: other)
        XCTAssertTrue(service.startsAfterCall)
        try await pass(0.6)
        service.togglePlayPause(fromApp: true)
        try await waitForSound()
        XCTAssertEqual(service.currentChannel?.id, "other")
        XCTAssertTrue(saved.store.snapshot.finished)
        service.callActiveOverride = false
    }

    /// The car's startup station, in a call: loaded, but nobody chose it, so nothing starts after the call either.
    func testTheStartupStationDuringACallDoesNotStartAfterIt() async throws {
        service.callActiveOverride = true
        service.sessionAvailableOverride = false
        XCTAssertTrue(service.playStartupStation(channel, in: [channel]))
        XCTAssertEqual(service.currentChannel?.id, channel.id)
        XCTAssertFalse(service.startsAfterCall)
        try await callEnds()
        try await pass(2.5)
        XCTAssertEqual(speaker.seconds, 0)
        XCTAssertEqual(audioRequests, 0)
    }

    /// AC10: no auto-resume keeps the buffer for the user's Play.
    func testInterruptionWithoutResumeBecomesPaused() async throws {
        try await playLive()
        try await postInterruption(.began)
        XCTAssertEqual(service.radioHold?.kind, .interrupted)
        let stream = try XCTUnwrap(service.liveStream)
        try await postInterruption(.began)  // a Siri-initiated call posts a second one
        XCTAssertTrue(service.liveStream === stream)
        try await postInterruption(.ended)
        XCTAssertEqual(service.radioHold?.kind, .paused)
        XCTAssertTrue(service.liveStream === stream)
        XCTAssertNil(service.interruptedSource)
    }

    func testInterruptionWithResumeContinuesFromTheBuffer() async throws {
        try await playLive()
        try await postInterruption(.began)
        age(20)
        XCTAssertEqual(service.statusText, "Interrupted · 0:20 saved")
        try await postInterruption(.ended, shouldResume: true)
        try await waitForSound()
        XCTAssertNil(service.radioHold)
        XCTAssertEqual(service.radioDelay, 20, accuracy: 2)
        XCTAssertEqual(audioRequests, 1)
    }

    /// A station libVLC opens itself. The delay: see testSettingOffPlaysDirectly.
    private func playDirect() async throws {
        let live = answer
        answer = { usleep(300_000); live($0, $1) }
        service.directStations = [channel.streamURL]
        try await playLive()
        XCTAssertNil(service.liveStream)
    }

    /// Siri for a moment: the player rides it out on its cache, also when iOS
    /// doesn't say to resume.
    func testShortInterruptionDoesNotStopADirectStation() async throws {
        service.updateBufferDuration(3)
        try await playDirect()
        let player = service.mediaPlayer
        let requests = audioRequests
        try await postInterruption(.began)
        XCTAssertNil(service.radioHold)
        try await pass(1)
        try await postInterruption(.ended)
        try await pass(0.8)
        try await waitForSound()
        XCTAssertTrue(service.mediaPlayer === player)
        XCTAssertEqual(audioRequests, requests)
        XCTAssertTrue(service.isActiveSession)
        XCTAssertNil(service.interruptedSource)
    }

    /// Longer than the cache: stopped, and live again when iOS says so.
    func testLongInterruptionOfADirectStation() async throws {
        for shouldResume in [true, false] {
            service.lastTeardownTime = .distantPast
            try await playDirect()
            try await postInterruption(.began)
            XCTAssertTrue(service.isRidingOutInterruption)
            try await wait { service.radioHold?.kind == .interrupted }
            XCTAssertEqual(service.statusText, "Paused")
            XCTAssertFalse(service.isPlaying)
            try await postInterruption(.ended, shouldResume: shouldResume)
            if shouldResume {
                try await waitForSound()
                XCTAssertEqual(service.radioDelay, 0)
            } else {
                XCTAssertEqual(service.radioHold?.kind, .paused)
            }
            service.stopFromUser()
        }
    }

    /// The player died during a short interruption: a restart may not take the
    /// session from another app either.
    func testRestartOfADirectStationWaitsForOtherAudio() async throws {
        service.updateBufferDuration(5)
        try await playDirect()
        try await postInterruption(.began)
        XCTAssertTrue(service.isRidingOutInterruption)
        service.mediaPlayer.stop()
        service.otherAudioPlayingOverride = true
        try await postInterruption(.ended, shouldResume: true)
        try await pass(1.5)
        speaker.clear()
        try await pass(1)
        XCTAssertEqual(speaker.seconds, 0)
        service.otherAudioPlayingOverride = false
        try await waitForSound()
    }

    /// A call stops the engine that kept a paused station recording in the
    /// background.
    func testCallWhilePausedKeepsRecording() async throws {
        try await playLive()
        service.pause()
        XCTAssertEqual(service.holdBackgroundTaskID, .invalid)
        try await postInterruption(.began)
        XCTAssertNotEqual(service.holdBackgroundTaskID, .invalid)
        XCTAssertEqual(service.radioHold?.kind, .paused)
        XCTAssertNotNil(service.liveStream)
        try await postInterruption(.ended)
        service.resume()
        XCTAssertEqual(service.holdBackgroundTaskID, .invalid)
    }

    /// Finding 4 (beads_mobilemusic-lfn): never over a call or another app.
    func testAutomaticResumeWaitsForOtherAudio() async throws {
        try await playLive()
        try await postInterruption(.began)
        age(20)
        service.otherAudioPlayingOverride = true
        try await postInterruption(.ended, shouldResume: true)
        speaker.clear()
        try await pass(2.5)
        XCTAssertEqual(speaker.seconds, 0)
        XCTAssertNotNil(service.radioHold)
        service.otherAudioPlayingOverride = false
        try await waitForSound()
        XCTAssertGreaterThan(service.radioDelay, 20)
        XCTAssertEqual(audioRequests, 1)
    }

    func testPauseWhileWaitingForOtherAudioCancelsTheResume() async throws {
        try await playLive()
        try await postInterruption(.began)
        service.otherAudioPlayingOverride = true
        try await postInterruption(.ended, shouldResume: true)
        try await pass(0.7)
        service.pause()
        service.otherAudioPlayingOverride = false
        try await pass(1.8)
        XCTAssertEqual(service.radioHold?.kind, .paused)
    }

    /// E12.
    func testPauseDuringInterruptionStaysPaused() async throws {
        try await playLive()
        try await postInterruption(.began)
        service.pause()
        XCTAssertNotNil(service.liveStream)
        try await postInterruption(.ended, shouldResume: true)
        try await pass(0.8)  // past the 0.5 s resume delay
        XCTAssertEqual(service.radioHold?.kind, .paused)
    }

    /// Finding 2: a session left over from a book sent interruptions, pause and
    /// play of the station to the book.
    func testRadioAfterAnAudiobookIsRadio() async throws {
        service.audiobookSession = audiobookSession()
        try await playLive()
        XCTAssertNil(service.audiobookSession)
        try await postInterruption(.began)
        XCTAssertEqual(service.radioHold?.kind, .interrupted)
        try await postInterruption(.ended, shouldResume: true)
        try await waitForSound()
        service.pause()
        XCTAssertNotNil(service.liveStream)
        service.resume()
        try await waitForSound()
        XCTAssertEqual(service.currentChannel?.id, channel.id)
    }

    func testLibraryTrackAfterAnAudiobookClosesTheBook() {
        service.audiobookSession = audiobookSession()
        let api = NavidromeAPI(host: URL(string: "http://127.0.0.1:1")!, username: "u", password: "p")
        let track = makeTrack(id: "t", title: "T")
        service.startLibraryTrack(track, inQueue: [track], at: 0, via: api)
        XCTAssertNil(service.audiobookSession)
        guard case .library = service.playbackSource else { return XCTFail("\(String(describing: service.playbackSource))") }
    }

    // MARK: Drops and network

    /// Finding 8: the buffer and the connection stay.
    func testNetworkChangeWhilePausedOrBehindChangesNothing() async throws {
        try await playLive()
        service.pause()
        age(30)
        service.networkPathMonitor.onTransition?("test")
        XCTAssertEqual(service.statusText, "Paused · 0:30 saved")
        service.resume()
        try await waitForSound()
        service.networkPathMonitor.onTransition?("test")
        try await waitForSound()
        XCTAssertEqual(service.radioDelay, 30, accuracy: 1)
        XCTAssertEqual(audioRequests, 1)
    }

    func testNetworkChangeWhileLiveReplacesOnlyTheConnection() async throws {
        try await playLive()
        let player = service.mediaPlayer
        service.networkPathMonitor.onTransition?("test")
        try await wait { audioRequests == 2 }
        try await waitForSound()
        XCTAssertTrue(service.mediaPlayer === player)
        XCTAssertEqual(service.radioDelay, 0)
    }

    /// libVLC is never opened while our own connection fails, so nothing may
    /// wait for it to report something.
    func testNetworkBackAfterAnErrorConnectsAgain() async throws {
        let live = answer
        let lock = NSLock()
        var isDown = true
        server.stop()
        server = LocalStreamServer { connection in
            if lock.withLock({ isDown }) { connection.head("403 Forbidden") } else { live(connection, 1) }
        }
        service.play(channel: channel)
        try await wait { service.error != nil }
        XCTAssertNil(service.liveStream, "the error state holds no connection")
        XCTAssertFalse(service.isBuffering)
        let before = audioRequests
        lock.withLock { isDown = false }
        service.networkPathMonitor.onTransition?("test")
        try await waitForSound()
        XCTAssertEqual(audioRequests, before + 1)
        XCTAssertNil(service.error)
    }

    /// Live, one drop, the retry failed as well: the network coming back counts,
    /// not the end of what is cached.
    func testNetworkBackAfterAFailedRetryWhileLiveConnectsAtOnce() async throws {
        let live = answer
        let audio = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-radio-fixture", withExtension: "mp3")))
        answer = { connection, number in
            switch number {
            case 1:
                connection.head("200 OK", ["Content-Type: audio/mpeg"])
                connection.stream(audio, bytesPerSecond: 8000, burst: 11, stopAt: 13)
            case 2: connection.head("503 Busy")
            default: live(connection, number)
            }
        }
        service.updateBufferDuration(8)
        try await playLive()
        let store = try XCTUnwrap(service.liveStream?.store)
        try await wait { store.snapshot.finished }
        service.networkPathMonitor.onTransition?("test")
        try await wait(4, "for a new connection") { audioRequests == 3 }
        service.updateBufferDuration(1)
    }

    func testNetworkBackAfterStopConnectsToNothing() async throws {
        server.stop()
        server = LocalStreamServer { $0.head("403 Forbidden") }
        service.play(channel: channel)
        try await wait { service.error != nil }
        service.stopFromUser()
        let before = server.requests.count
        service.networkPathMonitor.onTransition?("test")
        try await pass(1)
        XCTAssertEqual(server.requests.count, before)
        XCTAssertNil(service.currentChannel)
    }

    /// libVLC can end although our connection is fine. Nothing saved is lost,
    /// live or behind.
    func testPlayerThatEndsByItselfIsReopened() async throws {
        try await playLive()
        for pause in [0.0, 30] {
            if pause > 0 {
                service.pause()
                age(pause)
                service.resume()
                try await waitForSound()
            }
            let player = service.mediaPlayer
            service.liveStream?.playerStarted = Date().addingTimeInterval(-11)
            player.stop()
            try await wait { service.mediaPlayer !== player }
            try await waitForSound()
            XCTAssertEqual(service.radioDelay, pause, accuracy: 1)
            XCTAssertNil(service.probeStartTime)
        }
        XCTAssertEqual(server.requests.count, 1)
    }

    /// The server never hangs up by itself here.
    func testStopAndSleepTimerAreSilentAtOnce() async throws {
        let stops: [() -> Void] = [{ self.service.stopFromUser() }, { self.service.pause(bufferingRadio: false) }]
        for stop in stops {
            service.lastTeardownTime = .distantPast
            try await playLive()
            let start = Date()
            stop()
            XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "waiting for the connection would take 2 to 3 s")
            speaker.clear()
            try await pass(0.5)
            XCTAssertEqual(speaker.seconds, 0)
        }
    }

    /// The same when the station drops in the middle of listening.
    func testNetworkBackAfterADropMidListeningConnectsAgain() async throws {
        let live = answer
        let lock = NSLock()
        var isDown = false
        server.stop()
        server = LocalStreamServer { connection in
            if lock.withLock({ isDown }) { return _ = connection.head("403 Forbidden") }
            live(connection, 1)
        }
        try await playLive()
        lock.withLock { isDown = true }
        service.networkPathMonitor.onTransition?("test")  // the socket is dead
        try await wait(15) { service.error != nil }
        XCTAssertNil(service.liveStream)
        lock.withLock { isDown = false }
        service.lastPathReconnectTime = .distantPast
        service.lastTeardownTime = .distantPast
        service.networkPathMonitor.onTransition?("test")
        try await waitForSound()
        XCTAssertNil(service.error)
        XCTAssertFalse(service.rejoiningLive)
    }

    /// A retry that was waiting when the listener paused stays cancelled after
    /// Play, instead of starting the station a second time.
    func testPauseCancelsAPendingRetry() async throws {
        let live = answer
        answer = { connection, number in number == 1 ? _ = connection.head("503 Busy") : live(connection, number) }
        service.play(channel: channel)
        try await wait { service.probeStartTime != nil && server.requests.count >= 2 }
        service.pause()
        XCTAssertNil(service.reconnectInFlightSince)
        service.resume()
        try await waitForSound()
        try await pass(2)
        XCTAssertEqual(audioRequests, 2)
    }

    /// A second pause on a buffer that stopped growing offers what is left.
    func testSecondPauseAfterTheCaptureDied() async throws {
        let audio = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-radio-fixture", withExtension: "mp3")))
        answer = { connection, number in
            if number > 1 { return _ = connection.head("503 Busy") }
            connection.head("200 OK", ["Content-Type: audio/mpeg"])
            connection.stream(audio, bytesPerSecond: 8000, burst: 2, stopAt: 9)
        }
        try await playLive()
        let store = try XCTUnwrap(service.liveStream?.store)
        service.pause()
        try await wait(15) { store.snapshot.finished }
        try await pass(1)
        service.resume()
        speaker.clear()
        try await wait { speaker.seconds > 1.5 }
        service.pause()
        let hold = try XCTUnwrap(service.radioHold), pauses = try XCTUnwrap(service.liveStream?.pauses)
        let left = pauses - hold.since.timeIntervalSince(store.snapshot.lastArrival)
        XCTAssertLessThan(left, pauses - 4)
        XCTAssertEqual(service.statusText, TimeShift.statusLine(.held(.paused, saved: left)))
    }

    /// E4, E5: the saved audio plays out, then live with the toast.
    func testCaptureLostWhileBehindPlaysOutAndRejoins() async throws {
        let live = answer
        let audio = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-radio-fixture", withExtension: "mp3")))
        answer = { connection, number in
            switch number {
            case 1:
                connection.head("200 OK", ["Content-Type: audio/mpeg"])
                connection.stream(audio, bytesPerSecond: 8000, burst: 2, stopAt: 9)
            case 2: connection.head("503 Busy")
            default: live(connection, number)
            }
        }
        try await playLive()
        service.pause()
        let start = Date()
        try await pass(3)
        service.resume()
        XCTAssertEqual(service.radioDelay, Date().timeIntervalSince(start), accuracy: 0.3)
        try await wait(25, "for Back to live") { service.toast == "Back to live" }
        XCTAssertGreaterThan(speaker.seconds, 5, "played out first")
        XCTAssertEqual(service.radioDelay, 0)
        XCTAssertNil(service.error)
        XCTAssertEqual(audioRequests, 3)
    }

    /// The server was still down when the saved audio ran out.
    func testBackToLiveIsSaidAfterAFailedRejoin() async throws {
        let live = answer
        let lock = NSLock()
        var isDown = false
        server.stop()
        server = LocalStreamServer { connection in
            if lock.withLock({ isDown }) { connection.head("403 Forbidden") } else { live(connection, 1) }
        }
        try await playLive()
        service.pause()
        age(10)
        service.resume()
        lock.withLock { isDown = true }
        service.lastTeardownTime = .distantPast
        service.rejoinLive()
        try await wait { service.error != nil }
        XCTAssertNil(service.toast)
        lock.withLock { isDown = false }
        service.lastTeardownTime = .distantPast
        service.lastPathReconnectTime = .distantPast
        service.networkPathMonitor.onTransition?("test")
        try await wait(8, "for Back to live") { service.toast == "Back to live" }
        XCTAssertNil(service.error)
        XCTAssertFalse(service.rejoiningLive)
    }

    /// A rejoin that gave up for lack of data still says Back to live when the network returns,
    /// as on Android (beads_mobilemusic-oe4u).
    func testBackToLiveIsSaidAfterARejoinGaveUpForLackOfData() async throws {
        try await playLive()
        service.rejoiningLive = true
        service.hasReceivedData = false
        service.isReducedBufferRetry = true
        service.streamStartTime = Date().addingTimeInterval(-60)
        service.retryAfterBufferingTimeout()
        XCTAssertNotNil(service.error)
        XCTAssertTrue(service.rejoiningLive)
        service.lastTeardownTime = .distantPast
        service.lastPathReconnectTime = .distantPast
        service.networkPathMonitor.onTransition?("test")
        try await wait(8, "for Back to live") { service.toast == "Back to live" }
        XCTAssertFalse(service.rejoiningLive)
    }

    /// Finding 1, end to end: a 7 s gap behind live doesn't end playback.
    func testGapInArrivalWhileBehindIsCovered() async throws {
        let audio = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-radio-fixture", withExtension: "mp3")))
        answer = { connection, _ in
            connection.head("200 OK", ["Content-Type: audio/mpeg"])
            connection.stream(audio, bytesPerSecond: 8000, burst: 2, stopAt: 6)
            sleep(7)
            connection.stream(audio, bytesPerSecond: 8000, burst: 7)
        }
        try await playLive()
        service.pause()
        try await pass(5)
        service.resume()
        speaker.clear()
        try await wait(16) { speaker.seconds > 10 }
        XCTAssertGreaterThan(service.radioDelay, 4)
        XCTAssertEqual(audioRequests, 1)
        XCTAssertFalse(service.rejoiningLive)
    }
}
#endif
