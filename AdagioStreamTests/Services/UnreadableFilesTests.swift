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
        [Keys.customPlaylists, Keys.savedSongs, Keys.favorites, Keys.favoriteGroups, Keys.enabledGroups, Keys.channelIDs, settingsFile]
    }

    override func setUp() async throws {
        ABSPlaceSalt.useFixedForTests()
        await clear()
    }

    override func tearDown() async throws {
        await clear()
        ABSPlaceSalt.restoreForTests()
    }

    private func clear() async {
        for file in files { await persistence.delete(file) }
        await persistence.deleteSetAsideFiles()
        // A channel ID record left by another test would give the account here scoped IDs.
        ChannelIDRecord.defaults.removeObject(forKey: ChannelIDRecord.ownerKey)
    }

    private let locked = "can't be read right now. Restart your phone and try again. "
        + "If this keeps happening, start over with Settings → Advanced → Delete All My Data."
    private struct Failure: Error {}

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

    /// Damaged for good, as on Android: go on with an empty list, the next save keeps a copy.
    func testDamagedFilesAreCopiedAtTheNextSave() async throws {
        let garbage = Data("[{\"future\":1}]".utf8)
        for file in [Keys.customPlaylists, Keys.savedSongs, Keys.favorites, Keys.favoriteGroups, Keys.enabledGroups] {
            try garbage.write(to: await url(file))
        }
        let playlists = CustomPlaylistManager()
        await playlists.waitUntilHydrated()
        XCTAssertNotNil(playlists.createPlaylist(name: "New"))
        await playlists.waitUntilPersisted()
        let songs = SavedSongsManager()
        await songs.waitUntilLoaded()
        XCTAssertTrue(songs.toggleSave(track: track("New"), channel: nil))
        await songs.waitUntilPersisted()
        let manager = makeManager()
        await manager.loadChannels()
        await manager.toggleFavorite(manager.channels[0])
        await manager.toggleGroupFavorite("G")
        let kept = try await setAside()
        XCTAssertEqual(kept, Array(repeating: garbage, count: 4))
        // Enable All deletes the file; its copy stays.
        await manager.setAllGroupsEnabled(true)
        let all = try await setAside()
        XCTAssertEqual(all, Array(repeating: garbage, count: 5))
        XCTAssertNil(manager.refusedChange)

        await persistence.deleteSetAsideFiles()
        let left = try await setAside()
        XCTAssertTrue(left.isEmpty)
    }

    func testLoadingADamagedFileTwiceKeepsItsOnlyCopy() async throws {
        let garbage = Data("not json".utf8)
        try garbage.write(to: await url(Keys.favorites))
        for _ in 0..<20 {
            async let first: [String]? = persistence.stored(in: Keys.favorites)
            async let second: [String]? = persistence.stored(in: Keys.favorites)
            async let saved: Void = persistence.save(["new"], to: Keys.favorites)
            async let third: [String]? = persistence.stored(in: Keys.favorites)
            _ = try await (first, second, saved, third)
        }
        let kept = try await setAside()
        XCTAssertEqual(kept, [garbage])
        let current: [String]? = try await persistence.stored(in: Keys.favorites)
        XCTAssertEqual(current, ["new"])
    }

    /// A second read may still be running when the user changes what the first one loaded.
    func testAnOverlappingReadDoesNotDropAChange() async throws {
        var count = 0
        var lastRead: CheckedContinuation<Void, Never>?
        let lastStarted = expectation(description: "last read started")
        let manager = CustomPlaylistManager(playlistLoader: {
            count += 1
            if count == 1 { throw CocoaError(.fileReadNoPermission) }
            if count == 2 {
                await withCheckedContinuation { continuation in
                    lastRead = continuation
                    lastStarted.fulfill()
                }
            }
            return [CustomPlaylist(name: "Old")]
        }, playlistSaver: { _ in })
        let slow = Task { await manager.waitUntilHydrated() }
        await fulfillment(of: [lastStarted], timeout: 5)
        await manager.waitUntilHydrated()
        XCTAssertNotNil(manager.createPlaylist(name: "New"))
        lastRead?.resume()
        await slow.value
        XCTAssertEqual(manager.playlists.map(\.name), ["Old", "New"])
    }

    func testDeleteAllEmptiesTheListsInMemory() async throws {
        try await persistence.save([CustomPlaylist(name: "Old")], to: Keys.customPlaylists)
        try await persistence.save([song("Old")], to: Keys.savedSongs)
        let playlists = CustomPlaylistManager()
        let songs = SavedSongsManager()
        await playlists.waitUntilHydrated()
        await songs.waitUntilLoaded()
        NotificationCenter.default.post(name: .didDeleteAllData, object: nil)
        await wait(for: playlists.$playlists) { $0.isEmpty }
        await wait(for: songs.$songs) { $0.isEmpty }
    }

    func testFailedSavesAreReported() async throws {
        let playlists = CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in throw Failure() })
        await playlists.waitUntilHydrated()
        _ = playlists.createPlaylist(name: "New")
        await playlists.waitUntilPersisted()
        XCTAssertEqual(playlists.saveError?.hasPrefix("Failed to save playlists: "), true)

        let songs = SavedSongsManager(saver: { _ in throw Failure() })
        await songs.waitUntilLoaded()
        songs.toggleSave(track: track("New"), channel: nil)
        await songs.waitUntilPersisted()
        XCTAssertEqual(songs.saveError?.hasPrefix("Failed to save loved songs: "), true)
    }

    /// The groups of playlists read late are not new: the provider group the user hid stays
    /// hidden; only the custom channels of that name show (parity-t68.49).
    func testHiddenPlaylistGroupStaysHiddenAfterALockedStart() async throws {
        try await persistence.save(["Shown"], to: Keys.enabledGroups)
        let stored = [CustomPlaylist(name: "P", groups: ["Shown", "Hidden"].map(group))]
        try await persistence.save(stored, to: Keys.customPlaylists)
        try await setReadable(false, Keys.customPlaylists)
        let manager = makeManager(playlists: CustomPlaylistManager())
        manager.providerChannelLoader = { _ in
            [Channel(id: "h", name: "h", streamURL: URL(string: "https://example.com/h")!, group: "Hidden")]
        }
        await manager.loadPersistedSettings()
        await manager.loadChannels()
        XCTAssertFalse(manager.hasLoadedCompleteRawChannelGroupInventory)

        try await setReadable(true, Keys.customPlaylists)
        await manager.loadChannels()
        XCTAssertEqual(manager.channels.map(\.group), ["Shown", "Hidden"])
        XCTAssertEqual(manager.channels.map(\.isCustomPlaylist), [true, true])
        XCTAssertFalse(manager.isGroupEnabled("Hidden"))
        XCTAssertTrue(manager.hasLoadedCompleteRawChannelGroupInventory)
    }

    // MARK: - Loved songs

    func testLovedSongsThatCannotBeReadAreNotReplaced() async throws {
        try await persistence.save([song("Old")], to: Keys.savedSongs)
        try await setReadable(false, Keys.savedSongs)
        let manager = SavedSongsManager()
        await manager.waitUntilLoaded()
        let track = track("New")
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

    /// The tap meant "add", and the file read for it already has the favorite.
    func testAddingAFavoriteThatIsAlreadyStoredKeepsIt() async throws {
        try await persistence.save(["c"], to: Keys.favorites)
        try await persistence.save(["G"], to: Keys.favoriteGroups)
        for file in [Keys.favorites, Keys.favoriteGroups] { try await setReadable(false, file) }
        let manager = makeManager()
        await manager.loadChannels()
        for file in [Keys.favorites, Keys.favoriteGroups] { try await setReadable(true, file) }
        await manager.toggleFavorite(manager.channels[0])
        await manager.toggleGroupFavorite("G")
        XCTAssertEqual(manager.favoriteOrder, ["c"])
        XCTAssertEqual(manager.favoriteGroupOrder, ["G"])
        XCTAssertTrue(manager.channels[0].isFavorite)

        await manager.toggleFavorite(manager.channels[0])
        await manager.toggleGroupFavorite("G")
        XCTAssertTrue(manager.favoriteOrder.isEmpty)
        XCTAssertTrue(manager.favoriteGroupOrder.isEmpty)
    }

    /// Playlists are on screen long before an account with a slow server.
    func testAStarTappedWhileAccountsLoadKeepsTheStoredFavorites() async throws {
        try await persistence.save(["c", "x"], to: Keys.favorites)
        let playlists = CustomPlaylistManager(
            playlistLoader: { [CustomPlaylist(name: "Mine", groups: [self.group("P")])] }, playlistSaver: { _ in }
        )
        await playlists.waitUntilHydrated()
        let manager = makeManager(playlists: playlists)
        let started = expectation(description: "account load started")
        var account: CheckedContinuation<Void, Never>?
        manager.providerChannelLoader = { _ in
            await withCheckedContinuation { continuation in
                account = continuation
                started.fulfill()
            }
            return [Channel(id: "c", name: "c", streamURL: URL(string: "https://example.com/c")!, group: "G")]
        }
        let load = Task { await manager.loadChannels() }
        await fulfillment(of: [started], timeout: 5)
        manager.rebuildWithCustomPlaylists(from: playlists.playlists)
        let tapped: Channel = try XCTUnwrap(manager.channels.first)
        await manager.toggleFavorite(tapped)
        let saved: [String] = try await persistence.load(from: Keys.favorites)
        XCTAssertEqual(saved, ["c", "x", tapped.id])

        account?.resume()
        await load.value
        XCTAssertEqual(manager.favoriteOrder, ["c", "x", tapped.id])
        XCTAssertEqual(manager.channels.first { $0.id == "c" }?.isFavorite, true)
    }

    func testStarsShowBeforeTheAccountsHaveLoaded() async throws {
        let playlist = CustomPlaylist(name: "Mine", groups: [group("P")])
        let playlists = CustomPlaylistManager(playlistLoader: { [playlist] }, playlistSaver: { _ in })
        await playlists.waitUntilHydrated()
        let probe = makeManager(playlists: playlists)
        probe.rebuildWithCustomPlaylists(from: [playlist])
        let id: String = try XCTUnwrap(probe.channels.first?.id)
        try await persistence.save(["x", id], to: Keys.favorites)
        for playlistsFirst in [true, false] {
            let manager = makeManager(playlists: playlists)
            if playlistsFirst { manager.rebuildWithCustomPlaylists(from: [playlist]) }
            await manager.loadPersistedSettings()
            if !playlistsFirst { manager.rebuildWithCustomPlaylists(from: [playlist]) }
            XCTAssertEqual(manager.channels.first?.isFavorite, true, "playlists first: \(playlistsFirst)")
        }
    }

    /// Before the launch read has ended, "nothing hidden" is not what is stored.
    func testAGroupHiddenRightAtTheStartKeepsTheStoredChoices() async throws {
        try await persistence.save(["G", "Z9"], to: Keys.enabledGroups)
        let manager = ProviderManager(
            automaticallyLoad: true, settingsFilename: settingsFile,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }), store: .inMemory()
        )
        await manager.toggleGroupEnabled("G")
        let saved: [String] = try await persistence.load(from: Keys.enabledGroups)
        XCTAssertEqual(saved, ["Z9"])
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
        XCTAssertFalse(viewModel.needsSetup, "settings that can't be read don't mean a first start")
        await viewModel.updateArtworkDisplayMode(.channelLogo)
        XCTAssertEqual(AudioPlayerService.shared.artworkDisplayMode, .coverArt)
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

    /// The retry that comes with a change works: make the change, without a message.
    func testAChangeAfterTheUnlockIsMade() async throws {
        var stored = AppSettings.default
        stored.hasCompletedSetup = true
        try await persistence.save(stored, to: settingsFile)
        try await setReadable(false, settingsFile)
        let viewModel = makeViewModel()
        await viewModel.loadSettings()
        try await setReadable(true, settingsFile)
        await viewModel.updateOfflineMode(true)
        XCTAssertNil(viewModel.refusedChange)
        XCTAssertTrue(viewModel.settings.hasCompletedSetup && viewModel.settings.offlineMode)
    }

    func testAChangeRightAtTheStartKeepsTheStoredSettings() async throws {
        var stored = AppSettings.default
        stored.hasCompletedSetup = true
        try await persistence.save(stored, to: settingsFile)
        let viewModel = SettingsViewModel(
            audioPlayer: .shared, providerManager: makeManager(), settingsFilename: settingsFile, automaticallyLoad: true
        )
        await viewModel.updateOfflineMode(true)
        let saved: AppSettings = try await persistence.load(from: settingsFile)
        XCTAssertTrue(saved.hasCompletedSetup && saved.offlineMode)
    }

    func testASettingThatCannotBeSavedIsNotChanged() async throws {
        let manager = makeManager()
        let viewModel = SettingsViewModel(
            audioPlayer: .shared, providerManager: manager, settingsFilename: settingsFile, automaticallyLoad: false,
            settingsSaver: { _, _ in throw Failure() }
        )
        await viewModel.loadSettings()
        XCTAssertTrue(viewModel.needsSetup)
        await viewModel.updateChannelSortOrder(.alphabetical, providerManager: manager)
        let expected = "Your settings could not be saved on this device, so nothing was changed. Try again."
        XCTAssertEqual(viewModel.refusedChange, expected)
        XCTAssertEqual(viewModel.settings.channelSortOrder, .providerOrder)
        XCTAssertEqual(manager.channelSortOrder, .providerOrder)
    }

    private func makeViewModel() -> SettingsViewModel {
        SettingsViewModel(
            audioPlayer: .shared, providerManager: makeManager(), settingsFilename: settingsFile, automaticallyLoad: false
        )
    }

    /// Refusing every change would show the setup at each start.
    func testDamagedSettingsAreCopiedAtTheNextSave() async throws {
        let garbage = Data("not json".utf8)
        try garbage.write(to: await url(settingsFile))
        let viewModel = makeViewModel()
        async let other: Void = viewModel.loadSettings()
        await viewModel.loadSettings()
        await other
        await viewModel.updateOfflineMode(true)
        let saved: AppSettings = try await persistence.load(from: settingsFile)
        XCTAssertTrue(saved.offlineMode)
        let kept = try await setAside()
        XCTAssertEqual(kept, [garbage])
    }

    // MARK: - Offline audiobook progress

    func testQueuedProgressThatCannotBeReadIsNotReplaced() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        await ABSProgressSyncQueue(fileURL: file).enqueue(progress("old"), via: .queueTest(name: "u"))
        try setReadable(false, at: file)
        let queue = ABSProgressSyncQueue(fileURL: file)
        await queue.enqueue(progress("new"), via: .queueTest(name: "u"))
        let visible = await queue.snapshot()
        XCTAssertEqual(visible.map(\.libraryItemId), ["new"])

        try setReadable(true, at: file)
        let merged = await queue.snapshot()
        XCTAssertEqual(Set(merged.map(\.libraryItemId)), ["old", "new"])
        await queue.enqueue(progress("newer"), via: .queueTest(name: "u"))
        let reloaded = await ABSProgressSyncQueue(fileURL: file).snapshot()
        XCTAssertEqual(reloaded.count, 3)
    }

    /// The stored place is newer than the one in memory, or the other way round.
    func testTheNewestPlaceOfABookWins() async throws {
        for storedIsNewer in [true, false] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: file) }
            await ABSProgressSyncQueue(fileURL: file).enqueue(progress("b", at: 500, updated: 2), via: .queueTest(name: "u"))
            try setReadable(false, at: file)
            let queue = ABSProgressSyncQueue(fileURL: file)
            await queue.enqueue(progress("b", at: 100, updated: storedIsNewer ? 1 : 3), via: .queueTest(name: "u"))
            try setReadable(true, at: file)
            let places = await queue.snapshot()
            XCTAssertEqual(places.map(\.currentTime), [storedIsNewer ? 500 : 100])
        }
    }

    /// Sending what is in memory would later let the stored, older place replace it.
    func testNothingIsSentWhileTheQueueCannotBeRead() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        await ABSProgressSyncQueue(fileURL: file).enqueue(progress("b", at: 100, updated: 1), via: .queueTest(name: "u"))
        try setReadable(false, at: file)
        let queue = ABSProgressSyncQueue(fileURL: file)
        await queue.enqueue(progress("b", at: 500, updated: 2), via: .queueTest(name: "u"))
        MockURLProtocolHandler.reset()
        MockURLProtocolHandler.responder = { _ in .init(json: "{}") }
        let host = URL(string: "https://abs.example")!
        let auth = AudiobookshelfAuth(
            host: host, username: "u", password: "p", providerID: "queue", session: MockURLProtocolHandler.makeSession(),
            loadTokens: { _ in .init(accessToken: "a", refreshToken: "r") }, saveTokens: { _, _ in }, clearTokens: { _ in }
        )
        let api = AudiobookshelfAPI(host: host, auth: auth)
        let wasSent = await queue.flush(via: api)
        XCTAssertFalse(wasSent)
        try setReadable(true, at: file)
        let place = await queue.pendingPosition(forBook: "b", via: .queueTest(name: "u"))
        XCTAssertEqual(place, 500)
        MockURLProtocolHandler.reset()
    }

    /// A book played online while the phone is locked after a restart: the server has a newer
    /// place than the queue, which can't be read yet. After the unlock, the older queued place
    /// is never sent, also when the app is closed between the unlock and the flush.
    func testASyncBeforeTheFirstReadRemovesTheStoredOlderPlace() async throws {
        for isClosedAfterUnlock in [false, true] {
            let what = "closed after unlock: \(isClosedAfterUnlock)"
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: file) }
            let stored = ABSProgressSyncQueue(fileURL: file)
            await stored.enqueue(progress("b", at: 20, updated: 1), via: .queueTest(name: "u"))
            await stored.enqueue(progress("c", at: 5, updated: 1), via: .queueTest(name: "u"))
            try setReadable(false, at: file)

            let queue = ABSProgressSyncQueue(fileURL: file)  // the start after the restart
            await queue.enqueue(progress("b", at: 30, updated: 2), via: .queueTest(name: "u"))  // offline for a moment
            await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "b"), before: Date(), via: .queueTest(name: "u"))  // synced 0:50
            let locked = await queue.pendingPosition(forBook: "b", via: .queueTest(name: "u"))
            XCTAssertNil(locked, what)
            try setReadable(true, at: file)

            var sent: [String] = []
            MockURLProtocolHandler.reset()
            addTeardownBlock { MockURLProtocolHandler.reset() }
            MockURLProtocolHandler.responder = { request in
                if request.httpMethod == "GET" { return .init(json: #"{"id":"\#(request.url!.lastPathComponent)"}"#) }  // the item is there
                sent += Self.body(of: request).map(\.libraryItemId)
                return .init(json: "{}")
            }
            var flushing = queue
            if isClosedAfterUnlock {
                _ = await queue.isEmpty  // read once the phone is unlocked
                flushing = ABSProgressSyncQueue(fileURL: file)
            }
            let wasSent = await flushing.flush(via: .queueTest(name: "u"))  // the same account
            XCTAssertTrue(wasSent, what)
            XCTAssertEqual(sent, ["c"], what)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), what)
        }
    }

    /// A queue file that stays unreadable while the phone is unlocked is set aside after 10 minutes,
    /// or it would stop every flush for good (Android's nvm4). While the phone is locked it waits.
    func testAQueueThatStaysUnreadableIsSetAsideAfterTenMinutes() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        await ABSProgressSyncQueue(fileURL: file).enqueue(progress("old"), via: .queueTest(name: "u"))
        try setReadable(false, at: file)
        let start = Date()
        let clock = NSLockedBox(start)
        let unlocked = NSLockedBox(false)
        let queue = ABSProgressSyncQueue(fileURL: file, now: { clock.value }, isUnlocked: { unlocked.value })
        await queue.enqueue(progress("new"), via: .queueTest(name: "u"))
        var sent: [String] = []
        MockURLProtocolHandler.reset()
        addTeardownBlock { MockURLProtocolHandler.reset() }
        MockURLProtocolHandler.responder = { request in
            if request.httpMethod == "GET" { return .init(json: #"{"id":"\#(request.url!.lastPathComponent)"}"#) }  // the item is there
            sent += Self.body(of: request).map(\.libraryItemId)
            return .init(json: "{}")
        }

        for (minutes, isUnlocked) in [(0.0, false), (30, false), (30, true), (39, true)] {
            clock.update { $0 = start.addingTimeInterval(minutes * 60) }
            unlocked.update { $0 = isUnlocked }
            let wasSent = await queue.flush(via: .queueTest(name: "u"))
            XCTAssertFalse(wasSent, "\(minutes) min, unlocked: \(isUnlocked)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "locked time doesn't count")

        clock.update { $0 = start.addingTimeInterval(40 * 60) }
        let wasSent = await queue.flush(via: .queueTest(name: "u"))
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent, ["new"])
        let folder = await persistence.baseDirectoryURL()
        let aside = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "unreadable" }
        XCTAssertEqual(aside.count, 1, "its places are kept")
    }

    private nonisolated static func body(of request: URLRequest) -> [ABSProgressUpdate] {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
        }
        return (try? JSONDecoder().decode([ABSProgressUpdate].self, from: data)) ?? []
    }

    func testADamagedQueueIsKeptAndDeleteAllRemovesTheQueue() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        try Data("not json".utf8).write(to: file)
        let queue = ABSProgressSyncQueue(fileURL: file)
        await queue.enqueue(progress("old"), via: .queueTest(name: "u"))
        let kept = try await setAside()
        XCTAssertEqual(kept, [Data("not json".utf8)])

        await queue.deleteAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        // Made after the Delete All: one made before is refused.
        await queue.enqueue(progress("new", updated: Int64(Date().timeIntervalSince1970 * 1000) + 1), via: .queueTest(name: "u"))
        let left = await queue.snapshot()
        XCTAssertEqual(left.map(\.libraryItemId), ["new"])
    }

    func testADamagedQueueIsCopiedOnlyOnce() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        try Data("not json".utf8).write(to: file)
        for _ in 0..<2 { _ = await ABSProgressSyncQueue(fileURL: file).snapshot() }
        let kept = try await setAside()
        XCTAssertEqual(kept.count, 1)
    }

    // MARK: - Export

    func testAnExportFailsWhenAnAccountIsUnknown() async throws {
        let known = Provider(name: "A", type: .m3u(url: URL(string: "https://example.com/a")!, epgURL: nil))
        let json: String = try XCTUnwrap(String(bytes: JSONEncoder().encode(known), encoding: .utf8))
        let data = Data("[\(json),{\"name\":\"Future\"}]".utf8)
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: settingsFile,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: ProviderStore(read: { data }, save: { _ in })
        )
        await manager.loadProviders()
        XCTAssertEqual(manager.providers.map(\.name), ["A"])
        do {
            _ = try await DataExportService.exportAll(providerManager: manager, persistence: persistence)
            XCTFail("exported without the unknown account")
        } catch {
            let expected = "Some of your saved accounts can't be read by this version of the app, so nothing was exported. "
                + "Update the app and try again."
            XCTAssertEqual(error.localizedDescription, expected)
        }
    }

    func testAnExportFailsWhenSomethingStoredCannotBeRead() async throws {
        let exported = [
            (Keys.favorites, "favorites"), (Keys.savedSongs, "loved songs"), (Keys.customPlaylists, "playlists"),
            (Keys.favoriteGroups, "favorite groups"), (Keys.enabledGroups, "hidden groups"), (Keys.settings, "settings")
        ]
        let manager = makeManager()
        addTeardownBlock { await PersistenceService.shared.delete(Constants.StorageKeys.settings) }
        for (file, what) in exported {
            if file == Keys.settings {
                try await persistence.save(AppSettings.default, to: file)
            } else {
                try await persistence.save([String](), to: file)
            }
            try await setReadable(false, file)
            do {
                _ = try await DataExportService.exportAll(providerManager: manager, persistence: persistence)
                XCTFail("exported without \(what)")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Your \(what) " + locked)
            }
            try await setReadable(true, file)
        }
        let all = try await DataExportService.exportAll(providerManager: manager, persistence: persistence)
        XCTAssertEqual(all.accounts.map(\.name), ["A"])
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
        SavedSong(track: track(id), channel: nil)
    }

    private func track(_ id: String) -> SXMTrack {
        SXMTrack(id: id, title: id, artists: [], artworkURL: nil, startedAt: nil)
    }

    /// What was kept of damaged files.
    private func setAside() async throws -> [Data] {
        let folder = await persistence.baseDirectoryURL()
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "unreadable" }
            .map { try Data(contentsOf: $0) }
    }

    private func group(_ name: String) -> CustomPlaylistGroup {
        let url = URL(string: "https://example.com/\(name)")!
        return CustomPlaylistGroup(name: name, entries: [CustomPlaylistEntry(name: name, streamURL: url)])
    }

    private func progress(_ id: String, at time: Double = 1, updated: Int64 = 1) -> ABSProgressUpdate {
        ABSProgressUpdate(libraryItemId: id, currentTime: time, duration: 1000, lastUpdate: updated)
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
