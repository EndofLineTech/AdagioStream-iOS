// evf review finding 4: a repeated audiobook/episode preflight failure must
// produce a fresh `error` value change (nil, then the message again) so that
// removeDuplicates-based observers (CarPlay alert) and the tvOS / mini-player
// error lines see it, and a stale error never outlives the next play attempt.
//
// Offline mode + an item that isn't downloaded fails synchronously before any
// network or VLC work, so nothing here can hang the suite.
#if os(iOS)
import Combine
import XCTest
@testable import AdagioStream

@MainActor
final class AudiobookErrorResetTests: XCTestCase {
    private var player: AudioPlayerService { .shared }
    private var savedSettingsVM: SettingsViewModel?
    private var settingsVM: SettingsViewModel!
    private var savedDefaults: UserDefaults!
    private var cancellable: AnyCancellable?

    override func setUp() async throws {
        savedSettingsVM = player.settingsViewModel
        savedDefaults = LastPlayedItem.defaults
        LastPlayedItem.defaults = UserDefaults(suiteName: "AudiobookErrorResetTests")!
        settingsVM = SettingsViewModel(
            audioPlayer: player, providerManager: .shared,
            settingsFilename: "AudiobookErrorResetTests.json", automaticallyLoad: false
        )
        settingsVM.settings.offlineMode = true
        player.error = nil
    }

    override func tearDown() async throws {
        cancellable = nil
        player.error = nil
        player.settingsViewModel = savedSettingsVM
        LastPlayedItem.defaults.removePersistentDomain(forName: "AudiobookErrorResetTests")
        LastPlayedItem.defaults = savedDefaults
    }

    private func recordErrors() -> () -> [String?] {
        var values: [String?] = []
        cancellable = player.$error.dropFirst().sink { values.append($0) }
        return { values }
    }

    func testRepeatedAudiobookPreflightFailureEmitsFreshValue() {
        let book = Audiobook(id: "evf-not-downloaded", libraryItemId: "evf-not-downloaded",
                             libraryId: "L", title: "T", updatedAt: 0)
        let api = AudiobookshelfAPI(host: URL(string: "https://abs.example")!,
                                    auth: AudiobookshelfAuth(host: URL(string: "https://abs.example")!,
                                                             username: "u", password: "p", providerID: "pid"))
        let values = recordErrors()
        player.playAudiobook(book, via: api)
        player.playAudiobook(book, via: api)
        let msg = "This audiobook isn't downloaded for offline listening."
        XCTAssertEqual(values().removingConsecutiveDuplicates().filter { $0 == msg }.count, 2, "got \(values())")
    }

    func testRepeatedEpisodePreflightFailureEmitsFreshValue() {
        let episode = ABSEpisodeDTO(id: "evf-ep", title: "E", duration: nil)
        let context = PodcastPlaybackContext(libraryItemId: "evf-show", showTitle: "S", episodes: [episode])
        let api = AudiobookshelfAPI(host: URL(string: "https://abs.example")!,
                                    auth: AudiobookshelfAuth(host: URL(string: "https://abs.example")!,
                                                             username: "u", password: "p", providerID: "pid"))
        let values = recordErrors()
        player.playPodcastEpisode(episode, via: api, context: context)
        player.playPodcastEpisode(episode, via: api, context: context)
        let msg = "This episode isn't downloaded for offline listening."
        XCTAssertEqual(values().removingConsecutiveDuplicates().filter { $0 == msg }.count, 2, "got \(values())")
    }
}

private extension Array where Element == String? {
    func removingConsecutiveDuplicates() -> [String?] {
        reduce(into: []) { acc, value in if acc.last != .some(value) { acc.append(value) } }
    }
}
#endif
