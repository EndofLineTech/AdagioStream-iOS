#if !os(tvOS)
import XCTest
@testable import AdagioStream

/// The widget's button, with the app open and just started for it
/// (docs/design/ios-now-playing-widget.md §2 and AC3).
@MainActor
final class WidgetPlaybackTests: XCTestCase {
    private let player = AudioPlayerService.shared
    private let suiteName = "WidgetPlaybackTests"
    private var suite: UserDefaults!
    private var manager: ProviderManager!
    private var playback: WidgetPlayback!

    private let one = Channel(id: "1", name: "One", streamURL: URL(string: "http://127.0.0.1:1/one")!)
    private let two = Channel(id: "2", name: "Two", streamURL: URL(string: "http://127.0.0.1:1/two")!)

    override func setUp() async throws {
        player.stopFromUser()
        player.error = nil
        suite = UserDefaults(suiteName: suiteName)
        suite.removePersistentDomain(forName: suiteName)
        LastPlayedItem.defaults = suite
        let account = Provider(name: "A", type: .m3u(url: URL(string: "http://127.0.0.1:1/list")!, epgURL: nil))
        let stored = try JSONEncoder().encode([account])
        manager = ProviderManager(automaticallyLoad: false, store: ProviderStore(read: { stored }, save: { _ in }))
        manager.providerChannelLoader = { [one, two] _ in
            try await Task.sleep(nanoseconds: 300_000_000)
            return [one, two]
        }
        playback = WidgetPlayback(providerManager: manager, timeLimit: 5)
    }

    override func tearDown() async throws {
        player.stopFromUser()
        player.error = nil
        suite.removePersistentDomain(forName: suiteName)
        LastPlayedItem.defaults = .standard
    }

    private func pass(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    // MARK: What the button does

    private func check(_ play: Bool, _ expected: WidgetPlayback.Action, loaded: Bool = true, playing: Bool = false,
                       starting: Bool = false, error: Bool = false, line: UInt = #line) {
        let action = WidgetPlayback.action(play: play, isLoaded: loaded, isPlaying: playing, isStarting: starting, hasError: error)
        XCTAssertEqual(action, expected, line: line)
    }

    func testPlay() {
        check(true, .resumeLastPlayed, loaded: false)
        check(true, .resume)
        check(true, .resume, error: true)
        check(true, .resume, starting: true, error: true)
        check(true, .nothing, starting: true)
        check(true, .nothing, playing: true, starting: true)
    }

    func testPause() {
        check(false, .pause, playing: true, starting: true)
        check(false, .pause, starting: true)
        check(false, .nothing)
        // Left on Playing by a force-quit: Pause must not start anything.
        check(false, .nothing, loaded: false)
    }

    // MARK: App closed

    /// The accounts and channels are read while the button already waits.
    private func startApp() {
        let manager = manager!
        Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            await manager.loadProviders()
        }
    }

    func testPlayStartsTheLastChannel() async {
        LastPlayedItem.channel(id: "2", providerName: "A").save()
        startApp()
        await playback.perform(play: true)
        XCTAssertEqual(player.currentChannel?.id, "2")
        XCTAssertEqual(player.channels.map(\.id), ["1", "2"])
    }

    func testPlayDoesNothingWithNothingToResume() async {
        startApp()
        await playback.perform(play: true)
        XCTAssertFalse(player.hasActivePlayback)
    }

    func testPlayDoesNothingWhenTheChannelIsGone() async {
        LastPlayedItem.channel(id: "9", providerName: "A").save()
        startApp()
        await playback.perform(play: true)
        XCTAssertFalse(player.hasActivePlayback)
    }

    func testPauseStartsNothing() async {
        LastPlayedItem.channel(id: "2", providerName: "A").save()
        startApp()
        await playback.perform(play: false)
        XCTAssertFalse(player.hasActivePlayback)
    }

    func testPlayGivesUpAfterTheTimeLimit() async {
        LastPlayedItem.channel(id: "2", providerName: "A").save()
        let start = Date()
        await WidgetPlayback(providerManager: manager, timeLimit: 0.5).perform(play: true)  // never loads
        XCTAssertFalse(player.hasActivePlayback)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    // MARK: Never radio over something else

    /// The player remembers the last station, also after a book was played.
    func testPlayAfterABookDoesNotStartTheStationBeforeIt() async {
        player.play(channel: one)
        player.stopFromUser()
        LastPlayedItem.audiobook(id: "book").save()  // no Audiobookshelf account, so it can't be found
        startApp()
        await playback.perform(play: true)
        XCTAssertFalse(player.hasActivePlayback)
    }

    func testWhatTheListenerStartsMeanwhileStays() async throws {
        LastPlayedItem.channel(id: "2", providerName: "A").save()
        startApp()
        let press = Task { await playback.perform(play: true) }
        try await pass(0.3)
        player.play(channel: one)
        await press.value
        XCTAssertEqual(player.currentChannel?.id, "1")
    }

    func testAStopMeanwhileCancelsThePress() async throws {
        LastPlayedItem.channel(id: "2", providerName: "A").save()
        startApp()
        let press = Task { await playback.perform(play: true) }
        try await pass(0.3)
        player.stopFromUser()
        await press.value
        XCTAssertFalse(player.hasActivePlayback)
    }

    // MARK: App open

    func testPauseAndPlayKeepTheStation() async {
        player.play(channel: one)
        await playback.perform(play: false)
        XCTAssertEqual(player.currentChannel?.id, "1")
        XCTAssertFalse(player.isBuffering || player.isPlaying)
        await playback.perform(play: true)
        XCTAssertEqual(player.currentChannel?.id, "1")
        XCTAssertTrue(player.isBuffering || player.isPlaying)
    }

    /// The listener's own play is what may start sound after the sleep timer.
    func testPlayWorksAfterTheSleepTimerPaused() async {
        player.play(channel: one)
        player.sleepPause(.countdown(remaining: 0, minutes: 5))
        XCTAssertFalse(player.isBuffering || player.isPlaying)
        await playback.perform(play: true)
        XCTAssertEqual(player.currentChannel?.id, "1")
        XCTAssertTrue(player.isBuffering || player.isPlaying)
    }
}
#endif
