#if os(iOS)
import SwiftUI
import XCTest
@testable import AdagioStream

/// beads_mobilemusic-vk0a (PO, as Android szp5): the startup station plays only in the car (its start there:
/// `CarPlayCallTests.testWithNoCallTheStartupStationStarts`), and leaving the car stops all playback.
@MainActor
final class CarStartStopTests: XCTestCase {
    private let player = AudioPlayerService.shared
    private let station = Channel(id: "a", name: "A", streamURL: URL(string: "http://127.0.0.1:9/a")!, providerName: "P")

    override func setUp() async throws {
        player.stopFromUser()
    }

    override func tearDown() async throws {
        player.stopFromUser()
        player.audiobookSession = nil
        await PersistenceService.shared.delete(Constants.StorageKeys.settings)
    }

    func testOpeningTheAppOnThePhoneDoesNotPlayTheStartupStation() async throws {
        var settings = AppSettings.default
        settings.startupStreamID = station.id
        try await PersistenceService.shared.save(settings, to: Constants.StorageKeys.settings)
        let playlists = CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in })
        let providers = ProviderManager(automaticallyLoad: false, customPlaylistManager: playlists, store: .inMemory())
        await providers.loadProviders()
        providers.channels = [station]
        let view = ContentView()
            .environmentObject(player).environmentObject(providers)
            .environmentObject(SettingsViewModel(audioPlayer: player, providerManager: providers,
                                                 settingsFilename: Constants.StorageKeys.settings, automaticallyLoad: false))
            .environmentObject(SXMMetadataService.shared).environmentObject(SavedSongsManager.shared)
            .environmentObject(playlists).environmentObject(DownloadManager.shared)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        defer { window.isHidden = true }
        try await Task.sleep(for: .seconds(2))
        XCTAssertNil(player.currentChannel)
    }

    func testLeavingTheCarStopsAllPlaybackPausedOrNot() {
        for paused in [false, true] {
            player.play(channel: station)
            if paused { player.pause() }
            XCTAssertNotNil(player.currentChannel)
            CarPlaySceneDelegate().leaveCar()
            XCTAssertNil(player.currentChannel, paused ? "paused radio" : "playing radio")
            XCTAssertFalse(player.hasActivePlayback)
        }
        let host = URL(string: "https://abs.example")!
        let auth = AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: "vk0a",
                                      loadTokens: { _ in nil }, saveTokens: { _, _ in }, clearTokens: { _ in })
        let file = AudiobookTimeline.File(index: 0, startOffset: 0, duration: 100, contentPath: "/b")
        player.audiobookSession = AudiobookSession(
            book: Audiobook(id: "b", libraryItemId: "b", libraryId: "l", title: "Book", updatedAt: 0), sessionID: "s",
            timeline: AudiobookTimeline(files: [file]), api: AudiobookshelfAPI(host: host, auth: auth),
            startFile: file, startGlobalTime: 0, isOffline: true
        )
        CarPlaySceneDelegate().leaveCar()
        XCTAssertNil(player.audiobookSession, "a book")
    }
}
#endif
