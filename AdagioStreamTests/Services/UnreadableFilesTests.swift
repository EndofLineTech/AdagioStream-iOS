import Combine
import XCTest
@testable import AdagioStream

/// beads_mobilemusic-zzfn: a file that could not be read (a start before the first unlock)
/// is never replaced, and is read again later. A file without read permission stands in for
/// a locked device: it exists, reading it fails, and replacing it would work.
@MainActor
final class UnreadableFilesTests: XCTestCase {
    private typealias Keys = Constants.StorageKeys
    private let persistence = PersistenceService.shared
    private let settingsFile = "unreadable-files-tests-settings.json"
    private var files: [String] {
        [Keys.customPlaylists, Keys.savedSongs, Keys.favorites, Keys.favoriteGroups, Keys.enabledGroups, settingsFile]
    }

    override func setUp() async throws { await clear() }
    override func tearDown() async throws { await clear() }

    private func clear() async {
        for file in files { await persistence.delete(file) }
    }

    private let locked = "can't be read right now. Unlock the device and try again."
    private let undecodable = "can't be read by this version of the app. Update the app, "
        + "or start over with Settings → Advanced → Delete All My Data."

    // MARK: - Playlists

    func testPlaylistsThatCannotBeReadAreNotReplaced() async throws {
        try await persistence.save([CustomPlaylist(name: "Old")], to: Keys.customPlaylists)
        try await setReadable(false, Keys.customPlaylists)
        let manager = CustomPlaylistManager()
        await manager.waitUntilHydrated()
        _ = manager.createPlaylist(name: "New")
        XCTAssertEqual(manager.refusedMessage, "Your playlists " + locked)
        await manager.waitUntilPersisted()
        try await setReadable(true, Keys.customPlaylists)
        let kept: [CustomPlaylist] = try await persistence.load(from: Keys.customPlaylists)
        XCTAssertEqual(kept.map(\.name), ["Old"])

        // The next try reads them again.
        await manager.waitUntilHydrated()
        XCTAssertEqual(manager.playlists.map(\.name), ["Old"])
        _ = manager.createPlaylist(name: "New")
        await manager.waitUntilPersisted()
        let saved: [CustomPlaylist] = try await persistence.load(from: Keys.customPlaylists)
        XCTAssertEqual(saved.map(\.name), ["Old", "New"])
    }

    func testPlaylistsAndSongsAreReadAgainOnUnlockAndInTheForeground() async throws {
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification, UIScene.willEnterForegroundNotification] {
            try await persistence.save([CustomPlaylist(name: "Old")], to: Keys.customPlaylists)
            try await persistence.save([song("Old")], to: Keys.savedSongs)
            try await setReadable(false, Keys.customPlaylists)
            try await setReadable(false, Keys.savedSongs)
            let playlists = CustomPlaylistManager()
            let songs = SavedSongsManager()
            await playlists.waitUntilHydrated()
            await songs.waitUntilLoaded()
            try await setReadable(true, Keys.customPlaylists)
            try await setReadable(true, Keys.savedSongs)
            NotificationCenter.default.post(name: name, object: nil)
            await wait(for: playlists.$playlists) { !$0.isEmpty }
            await wait(for: songs.$songs) { !$0.isEmpty }
        }
    }

    func testPlaylistsThatCannotBeDecodedAreKeptUntilDeleteAll() async throws {
        let garbage = Data("[{\"future\":1}]".utf8)
        let file = await url(Keys.customPlaylists)
        try garbage.write(to: file)
        let manager = CustomPlaylistManager()
        await manager.waitUntilHydrated()
        _ = manager.createPlaylist(name: "New")
        XCTAssertEqual(manager.refusedMessage, "Your playlists " + undecodable)
        await manager.waitUntilPersisted()
        XCTAssertEqual(try Data(contentsOf: file), garbage)

        await persistence.delete(Keys.customPlaylists)
        NotificationCenter.default.post(name: .didDeleteAllData, object: nil)
        await wait(for: manager.$problem) { $0 == nil }
        _ = manager.createPlaylist(name: "New")
        XCTAssertEqual(manager.playlists.map(\.name), ["New"])
        await manager.waitUntilPersisted()
    }

    /// The groups of playlists read late are not new: what the user hid stays hidden.
    func testHiddenPlaylistGroupStaysHiddenAfterALockedStart() async throws {
        try await persistence.save(["Shown"], to: Keys.enabledGroups)
        let stored = [CustomPlaylist(name: "P", groups: ["Shown", "Hidden"].map(group))]
        try await persistence.save(stored, to: Keys.customPlaylists)
        try await setReadable(false, Keys.customPlaylists)
        let manager = makeManager(playlists: CustomPlaylistManager())
        manager.providers = []
        await manager.loadPersistedSettings()
        await manager.loadChannelsWithoutProviders()
        XCTAssertFalse(manager.hasLoadedCompleteRawChannelGroupInventory)

        try await setReadable(true, Keys.customPlaylists)
        await manager.loadChannels()
        XCTAssertEqual(manager.channels.map(\.group), ["Shown"])
        XCTAssertTrue(manager.hasLoadedCompleteRawChannelGroupInventory)
    }

    // MARK: - Loved songs

    func testLovedSongsThatCannotBeReadAreNotReplaced() async throws {
        try await persistence.save([song("Old")], to: Keys.savedSongs)
        try await setReadable(false, Keys.savedSongs)
        let manager = SavedSongsManager()
        await manager.waitUntilLoaded()
        let track = SXMTrack(id: "New", title: "New", artists: [], artworkURL: nil, startedAt: nil)
        XCTAssertFalse(manager.toggleSave(track: track, channel: nil))
        XCTAssertEqual(manager.refusedMessage, "Your loved songs " + locked)
        XCTAssertTrue(manager.songs.isEmpty)
        try await setReadable(true, Keys.savedSongs)
        await manager.waitUntilLoaded()
        XCTAssertEqual(manager.songs.map(\.trackID), ["Old"])
        XCTAssertTrue(manager.toggleSave(track: track, channel: nil))
        XCTAssertEqual(manager.songs.map(\.trackID), ["New", "Old"])
    }

    // MARK: - Favorites and hidden groups

    func testFavoritesThatCannotBeReadAreNotReplaced() async throws {
        try await persistence.save(["old"], to: Keys.favorites)
        try await persistence.save(["Old"], to: Keys.favoriteGroups)
        for file in [Keys.favorites, Keys.favoriteGroups] { try await setReadable(false, file) }
        let manager = makeManager()
        await manager.loadChannels()
        await manager.toggleFavorite(manager.channels[0])
        XCTAssertEqual(manager.refusedChange, "Your favorites " + locked)
        await manager.clearFavorites()
        await manager.toggleGroupFavorite("G")
        XCTAssertEqual(manager.refusedChange, "Your favorite groups " + locked)

        for file in [Keys.favorites, Keys.favoriteGroups] { try await setReadable(true, file) }
        let channels: [String] = try await persistence.load(from: Keys.favorites)
        let groups: [String] = try await persistence.load(from: Keys.favoriteGroups)
        XCTAssertEqual(channels, ["old"])
        XCTAssertEqual(groups, ["Old"])

        await manager.toggleFavorite(manager.channels[0])
        await manager.toggleGroupFavorite("G")
        XCTAssertEqual(manager.favoriteOrder, ["old", "c"])
        XCTAssertEqual(manager.favoriteGroupOrder, ["Old", "G"])
    }

    func testHiddenGroupsOfALockedFileAreNotReplaced() async throws {
        try await persistence.save(["H"], to: Keys.enabledGroups)
        try await setReadable(false, Keys.enabledGroups)
        let manager = makeManager()
        await manager.loadChannels()
        await manager.toggleGroupEnabled("G")
        XCTAssertEqual(manager.refusedChange, "Your hidden groups " + locked)
        await manager.setAllGroupsEnabled(true)
        try await setReadable(true, Keys.enabledGroups)
        let kept: [String] = try await persistence.load(from: Keys.enabledGroups)
        XCTAssertEqual(kept, ["H"])
    }

    // MARK: - Settings (beads_mobilemusic-jchl)

    func testSettingsAreReadAgainAfterALockedStart() async throws {
        var stored = AppSettings.default
        stored.channelSortOrder = .alphabetical
        stored.hasCompletedSetup = true
        try await persistence.save(stored, to: settingsFile)
        try await setReadable(false, settingsFile)
        let manager = makeManager()
        await manager.loadPersistedSettings()
        let viewModel = SettingsViewModel(
            audioPlayer: .shared, providerManager: manager, settingsFilename: settingsFile, automaticallyLoad: false
        )
        await viewModel.loadSettings()
        XCTAssertFalse(viewModel.hasLoadedSettings)
        await viewModel.updateOfflineMode(true)
        XCTAssertEqual(viewModel.refusedChange, "Your settings " + locked)
        XCTAssertFalse(viewModel.settings.offlineMode)
        let saved = await viewModel.updateSXMGroupSelection(["X"])
        XCTAssertFalse(saved)
        XCTAssertEqual(viewModel.settingsError, "Your settings " + locked)

        try await setReadable(true, settingsFile)
        let kept: AppSettings = try await persistence.load(from: settingsFile)
        XCTAssertTrue(kept.hasCompletedSetup)
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await wait(for: viewModel.$settings) { $0.hasCompletedSetup }
        await wait(for: manager.$channelSortOrder) { $0 == .alphabetical }
        await viewModel.updateOfflineMode(true)
        XCTAssertNil(viewModel.refusedChange)
        let changed: AppSettings = try await persistence.load(from: settingsFile)
        XCTAssertTrue(changed.offlineMode && changed.hasCompletedSetup)
    }

    /// Refusing every change would show the setup at each start, so these are set aside.
    func testSettingsThatCannotBeDecodedAreSetAside() async throws {
        let garbage = Data("not json".utf8)
        try garbage.write(to: await url(settingsFile))
        let viewModel = SettingsViewModel(
            audioPlayer: .shared, providerManager: makeManager(), settingsFilename: settingsFile, automaticallyLoad: false
        )
        await viewModel.loadSettings()
        await viewModel.updateOfflineMode(true)
        let saved: AppSettings = try await persistence.load(from: settingsFile)
        XCTAssertTrue(saved.offlineMode)
        let aside = await url(settingsFile + ".unreadable")
        XCTAssertEqual(try Data(contentsOf: aside), garbage)
        await persistence.delete(settingsFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
    }

    // MARK: - Offline audiobook progress

    func testQueuedProgressThatCannotBeReadIsNotReplaced() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        await ABSProgressSyncQueue(fileURL: file).enqueue(progress("old"))
        try setReadable(false, at: file)
        let queue = ABSProgressSyncQueue(fileURL: file)
        await queue.enqueue(progress("new"))
        let visible = await queue.snapshot()
        XCTAssertEqual(visible.map(\.libraryItemId), ["new"])

        try setReadable(true, at: file)
        let merged = await queue.snapshot()
        XCTAssertEqual(Set(merged.map(\.libraryItemId)), ["old", "new"])
        await queue.enqueue(progress("newer"))
        let reloaded = await ABSProgressSyncQueue(fileURL: file).snapshot()
        XCTAssertEqual(reloaded.count, 3)
    }

    // MARK: - Helpers

    private func url(_ file: String) async -> URL {
        await persistence.baseDirectoryURL().appendingPathComponent(file)
    }

    private func setReadable(_ readable: Bool, _ file: String) async throws {
        try setReadable(readable, at: await url(file))
    }

    private func setReadable(_ readable: Bool, at url: URL) throws {
        let permissions: Int = readable ? 0o600 : 0
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    private func wait<P: Publisher>(
        for publisher: P, until isDone: @escaping (P.Output) -> Bool
    ) async where P.Failure == Never {
        let done = expectation(description: "published")
        let waiting = publisher.first(where: isDone).sink { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
        waiting.cancel()
    }

    private func song(_ id: String) -> SavedSong {
        SavedSong(track: SXMTrack(id: id, title: id, artists: [], artworkURL: nil, startedAt: nil), channel: nil)
    }

    private func group(_ name: String) -> CustomPlaylistGroup {
        let url = URL(string: "https://example.com/\(name)")!
        return CustomPlaylistGroup(name: name, entries: [CustomPlaylistEntry(name: name, streamURL: url)])
    }

    private func progress(_ id: String) -> ABSProgressUpdate {
        ABSProgressUpdate(libraryItemId: id, currentTime: 1, duration: 2)
    }

    /// One account with one channel "c" in group "G".
    private func makeManager(playlists: CustomPlaylistManager? = nil) -> ProviderManager {
        let playlists = playlists ?? CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in })
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: settingsFile, customPlaylistManager: playlists, store: .inMemory()
        )
        manager.sxmChannelMatcher = { _, _ in }
        manager.providerChannelLoader = { _ in
            [Channel(id: "c", name: "c", streamURL: URL(string: "https://example.com/c")!, group: "G")]
        }
        manager.providers = [Provider(name: "A", type: .m3u(url: URL(string: "https://example.com/a")!, epgURL: nil))]
        return manager
    }
}
