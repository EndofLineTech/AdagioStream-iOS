import XCTest
@testable import AdagioStream

/// beads_mobilemusic-wejo: channel IDs across accounts, and the saved data that holds them.
@MainActor
final class ChannelIDsTests: XCTestCase {
    private typealias Keys = Constants.StorageKeys
    private let persistence = PersistenceService.shared
    private let settingsFile = "channel-ids-tests-settings.json"
    private let recordFile = "channelIDs.json"
    private let favoritesCopy = "favorites-before-account-ids.json"
    private struct Offline: Error {}

    /// What each account's server sends; nil fails.
    private var servers: [UUID: [Channel]?] = [:]
    private let first = Provider(name: "First", type: ChannelIDsTests.xtream("one"))
    private let second = Provider(name: "Second", type: ChannelIDsTests.xtream("two"))

    override func setUp() async throws {
        await clear()
        LastPlayedItem.defaults = try XCTUnwrap(UserDefaults(suiteName: "ChannelIDsTests"))
        LastPlayedItem.clear()
    }

    override func tearDown() async throws {
        await clear()
        LastPlayedItem.clear()
        LastPlayedItem.defaults = .standard
    }

    private func clear() async {
        let folder = await persistence.baseDirectoryURL()
        for file in [Keys.favorites, Keys.enabledGroups, Keys.favoriteGroups, recordFile, favoritesCopy, settingsFile] {
            try? setWritable(true, folder)
            await persistence.delete(file, keepingCopy: false)
        }
        await persistence.deleteSetAsideFiles()
    }

    // MARK: - Every channel of every account

    func testTwoXtreamAccountsWithTheSameStreamNumbersKeepAllChannels() async {
        servers = [first.id: channels("one", 1, 2, 3), second.id: channels("two", 1, 2, 3)]
        let manager = await load([first, second])
        XCTAssertEqual(manager.channels.map(\.name), ["one 1", "one 2", "one 3", "two 1", "two 2", "two 3"])
        XCTAssertEqual(Set(manager.channels.map(\.id)).count, 6)
        XCTAssertEqual(manager.channels.prefix(3).map(\.id), ["1", "2", "3"])
        XCTAssertEqual(manager.channels.last?.id, "\(second.id.uuidString):3")
        XCTAssertEqual(manager.channels.map(\.sourceID), ["1", "2", "3", "1", "2", "3"])
        XCTAssertEqual(manager.channels.last?.epgKey, "stream:3")
    }

    func testOneAccountKeepsItsIDs() async throws {
        try await persistence.save(["2"], to: Keys.favorites)
        servers = [first.id: channels("one", 1, 2)]
        let manager = await load([Provider(name: "Music", type: .subsonic(host: Self.url("m"), username: "", password: "")), first])
        XCTAssertEqual(manager.channels.map(\.id), ["1", "2"])
        XCTAssertEqual(manager.favoriteChannels.map(\.id), ["2"])
        await assertFavorites(["2"])
        let copied = await persistence.fileExists(favoritesCopy)
        XCTAssertFalse(copied)
    }

    func testIDsDoNotDependOnWhichAccountsLoad() async {
        let expected = ["\(second.id.uuidString):1"]
        servers = [first.id: nil, second.id: channels("two", 1)]
        let failing = await load([first, second])
        XCTAssertEqual(failing.channels.map(\.id), expected)

        var off = first
        off.isEnabled = false
        let disabled = await load([off, second])
        XCTAssertEqual(disabled.channels.map(\.id), expected)
        let deleted = await load([second])
        XCTAssertEqual(deleted.channels.map(\.id), expected)
    }

    /// Accounts come back in another order, for example through iCloud.
    func testTheFirstAccountIsChosenOnce() async {
        servers = [first.id: channels("one", 1), second.id: channels("two", 1)]
        _ = await load([first, second])
        let manager = await load([second, first])
        XCTAssertEqual(manager.channels.map(\.id), ["\(second.id.uuidString):1", "1"])
    }

    /// Someone with one account deletes it and adds it again: favourites come back, as before.
    func testTheOnlyAccountAddedAgainKeepsItsIDs() async throws {
        try await persistence.save(["1"], to: Keys.favorites)
        servers = [first.id: channels("one", 1), second.id: channels("one", 1)]
        _ = await load([first])
        _ = await load([])
        let manager = await load([second])
        XCTAssertEqual(manager.favoriteChannels.map(\.id), ["1"])
    }

    // MARK: - Exact copies

    func testTheSameAccountAddedTwiceIsListedOnce() async throws {
        try await persistence.save(["2"], to: Keys.favorites)
        let twin = Provider(name: "Again", type: first.type)
        servers = [first.id: channels("one", 1, 2), twin.id: channels("one", 1, 2)]
        let both = await load([first, twin])
        XCTAssertEqual(both.channels.map(\.id), ["1", "2"])

        // The favourite shows with either of them, whichever account it was saved with.
        var off = first
        off.isEnabled = false
        let manager = await load([off, twin])
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["one 2"])
        await manager.toggleFavorite(manager.channels[0])
        let again = await load([first, twin])
        XCTAssertEqual(again.favoriteChannels.map(\.name), ["one 2", "one 1"])

        // Deleting the first one leaves the other's channels as favourites.
        let deleted = await again.deleteProvider(first)
        XCTAssertTrue(deleted)
        await again.loadChannels()
        XCTAssertEqual(again.favoriteChannels.map(\.name), ["one 2", "one 1"])
        await assertFavorites(["\(twin.id.uuidString):2", "\(twin.id.uuidString):1"])
    }

    func testTheSameStreamInAnotherGroupIsNoCopy() async {
        let other = [channel("1", "x", address: "one/1", group: "Other")]
        servers = [first.id: channels("one", 1), second.id: other]
        let manager = await load([first, second])
        XCTAssertEqual(manager.channels.map(\.group), ["G", "Other"])
    }

    func testRepeatedGuideIDsInOnePlaylistAllShow() async {
        let playlist = M3UParser.parse(content: """
        #EXTM3U
        #EXTINF:-1 tvg-id="x" group-title="A",One
        http://example.com/1
        #EXTINF:-1 tvg-id="x" group-title="B",One
        http://example.com/1
        """)
        servers = [first.id: playlist, second.id: playlist]
        let manager = await load([first, second])
        XCTAssertEqual(manager.channels.map(\.id), ["x", "x#2"])
    }

    // MARK: - Saved data

    func testSavedDataOfAnotherAccountIsConverted() async throws {
        try await persistence.save(["7", "1", "gone", "8"], to: Keys.favorites)
        servers = [first.id: channels("one", 1), second.id: channels("two", 1, 7, 8)]
        LastPlayedItem.channel(id: "1", providerName: "Second").save()
        let manager = await load([first, second])
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7", "one 1", "two 8"])
        let prefix = second.id.uuidString
        await assertFavorites(["\(prefix):7", "1", "gone", "\(prefix):8"])
        let copy: [String] = try await persistence.load(from: favoritesCopy)
        XCTAssertEqual(copy, ["7", "1", "gone", "8"])
        XCTAssertEqual(LastPlayedItem.load(), .channel(id: "\(prefix):1", providerName: "Second"))

        // Again: nothing changes, and the first copy stays.
        let again = await load([first, second])
        XCTAssertEqual(again.favoriteChannels.map(\.name), ["two 7", "one 1", "two 8"])
        await assertFavorites(["\(prefix):7", "1", "gone", "\(prefix):8"])
        let kept: [String] = try await persistence.load(from: favoritesCopy)
        XCTAssertEqual(kept, copy)
    }

    func testFavouritesShowWhileAnAccountIsOffOrFailing() async throws {
        try await persistence.save(["7"], to: Keys.favorites)
        var third = Provider(name: "Third", type: Self.xtream("three"))
        third.isEnabled = false
        servers = [first.id: channels("one", 1), second.id: channels("two", 1, 7), third.id: channels("three", 9)]
        let manager = await load([first, second, third])
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7"])
        XCTAssertEqual(manager.channel(savedAs: "7")?.name, "two 7")
        await assertFavorites(["7"])

        // The star can be taken away and put back.
        let seven = try XCTUnwrap(manager.channels.last)
        await manager.toggleFavorite(seven)
        XCTAssertTrue(manager.favoriteChannels.isEmpty)
        XCTAssertEqual(manager.channels.last?.isFavorite, false)
        await assertFavorites([])
        await manager.toggleFavorite(seven)
        await assertFavorites(["\(second.id.uuidString):7"])
    }

    func testFavouritesShowWhileTheFirstAccountFailsAtTheFirstLaunch() async throws {
        try await persistence.save(["7", "1"], to: Keys.favorites)
        servers = [first.id: nil, second.id: channels("two", 1, 7)]
        let manager = await load([first, second])
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7", "two 1"]) // as the old version shows them
        await assertFavorites(["7", "1"])

        servers[first.id] = channels("one", 1)
        await manager.loadChannels()
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7", "one 1"])
        await assertFavorites(["\(second.id.uuidString):7", "1"])
    }

    /// A channel known to be the first account's never turns into another account's.
    func testAFavouriteOfTheFirstAccountNeverBecomesAnotherChannel() async throws {
        try await persistence.save(["1"], to: Keys.favorites)
        servers = [first.id: channels("one", 1, 2), second.id: channels("two", 1)]
        _ = await load([first, second])
        servers[first.id] = channels("one", 2) // missing today
        let missing = await load([first, second])
        XCTAssertTrue(missing.favoriteChannels.isEmpty)
        servers[first.id] = channels("one", 1, 2)
        await missing.loadChannels()
        XCTAssertEqual(missing.favoriteChannels.map(\.name), ["one 1"])

        let deleted = await load([second])
        XCTAssertTrue(deleted.favoriteChannels.isEmpty)
        await assertFavorites(["1"])
    }

    /// The first account was dead since the update, so the favourites can't be told apart.
    func testDeletingAFirstAccountThatNeverLoadedConvertsTheOthers() async throws {
        try await persistence.save(["1"], to: Keys.favorites)
        servers = [first.id: nil, second.id: channels("two", 1)]
        _ = await load([first, second])
        let manager = await load([second])
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 1"])
        await assertFavorites(["\(second.id.uuidString):1"])
    }

    func testAnIDInTwoOtherAccountsIsNotConverted() async throws {
        try await persistence.save(["7"], to: Keys.favorites)
        let third = Provider(name: "Third", type: Self.xtream("three"))
        servers = [first.id: channels("one", 1), second.id: channels("two", 7), third.id: channels("three", 7)]
        let manager = await load([first, second, third])
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7"])
        await assertFavorites(["7"])
    }

    // MARK: - Files that can't be used, as in UnreadableFilesTests

    func testLockedFavouritesAreNotConvertedUntilTheyCanBeRead() async throws {
        try await persistence.save(["7"], to: Keys.favorites)
        try await setReadable(false, Keys.favorites)
        servers = [first.id: channels("one", 1), second.id: channels("two", 7)]
        let manager = await load([first, second])
        try await setReadable(true, Keys.favorites)
        await assertFavorites(["7"])
        await manager.loadChannels()
        await assertFavorites(["\(second.id.uuidString):7"])
    }

    func testDamagedFavouritesAreLeftAlone() async throws {
        let garbage = Data("not json".utf8)
        let file = await persistence.baseDirectoryURL().appendingPathComponent(Keys.favorites)
        try garbage.write(to: file)
        servers = [first.id: channels("one", 1), second.id: channels("two", 7)]
        _ = await load([first, second])
        XCTAssertEqual(try Data(contentsOf: file), garbage)
    }

    func testWithoutTheStoredChoiceNothingIsConverted() async throws {
        servers = [first.id: channels("one", 1), second.id: channels("two", 7)]
        _ = await load([first, second])
        try await persistence.save(["7"], to: Keys.favorites)
        try await setReadable(false, recordFile)
        let manager = await load([first, second])
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7"])
        await assertFavorites(["7"])
        try await setReadable(true, recordFile)
        await manager.loadChannels()
        await assertFavorites(["\(second.id.uuidString):7"])
    }

    func testAFailedSaveLeavesTheOldFavourites() async throws {
        servers = [first.id: channels("one", 1), second.id: channels("two", 7)]
        _ = await load([first, second])
        try await persistence.save(["7"], to: Keys.favorites)
        let folder = await persistence.baseDirectoryURL()
        for hasCopy in [false, true] { // the copy fails, then the save itself
            if hasCopy { try await persistence.save(["7"], to: favoritesCopy) }
            try setWritable(false, folder)
            let manager = await load([first, second])
            try setWritable(true, folder)
            XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7"])
            XCTAssertNil(manager.error)
            await assertFavorites(["7"])
        }
        _ = await load([first, second])
        await assertFavorites(["\(second.id.uuidString):7"])
    }

    // MARK: - Startup channel and CarPlay station

    func testStartupChannelAndCarPlayStationAreConverted() async throws {
        try await persistence.save(settings(startup: "7", station: "1", "Second"), to: settingsFile)
        servers = [first.id: channels("one", 1), second.id: channels("two", 1, 7)]
        let manager = await load([first, second])
        let model = settingsModel(manager)
        await model.loadSettings()
        await model.convertSavedChannels()
        let saved: AppSettings = try await persistence.load(from: settingsFile)
        let prefix = second.id.uuidString
        XCTAssertEqual(saved.startupStreamID, "\(prefix):7")
        XCTAssertEqual(saved.carPlayReconnectSpecificChannel, .init(channelID: "\(prefix):1", providerName: "Second"))
        XCTAssertEqual(model.settings, saved)
    }

    func testStartupChannelAndCarPlayStationResolveBeforeTheyAreConverted() async {
        servers = [first.id: channels("one", 1), second.id: channels("two", 1, 7), UUID(): nil]
        let manager = await load([first, second, Provider(name: "Off", type: Self.xtream("off"), isEnabled: false)])
        XCTAssertEqual(manager.channel(savedAs: "7")?.name, "two 7")
        XCTAssertEqual(manager.channel(savedAs: "1")?.name, "one 1")
        XCTAssertEqual(manager.channel(savedAs: "1", account: "First")?.name, "one 1")
        XCTAssertEqual(manager.channel(savedAs: "1", account: "Second")?.name, "two 1")
        XCTAssertNil(manager.channel(savedAs: "7", account: "First"))
        XCTAssertNil(manager.channel(savedAs: "1", account: "Renamed"))
        XCTAssertEqual(manager.channel(savedAs: "\(second.id.uuidString):1", account: "Second")?.name, "two 1")
    }

    func testTwoAccountsWithTheSameName() async {
        let same = Provider(name: "First", type: Self.xtream("two"))
        servers = [first.id: channels("one", 1), same.id: channels("two", 1, 7)]
        LastPlayedItem.channel(id: "1", providerName: "First").save()
        let manager = await load([first, same])
        XCTAssertEqual(manager.channel(savedAs: "1", account: "First")?.name, "one 1")
        XCTAssertEqual(manager.channel(savedAs: "7", account: "First")?.name, "two 7")
        XCTAssertEqual(LastPlayedItem.load(), .channel(id: "1", providerName: "First"))
    }

    func testAFailedSettingsSaveLeavesTheOldOnes() async throws {
        try await persistence.save(settings(startup: "7", station: "7", "Second"), to: settingsFile)
        servers = [first.id: channels("one", 1), second.id: channels("two", 7)]
        let manager = await load([first, second])
        let model = settingsModel(manager) { _, _ in throw Offline() }
        await model.loadSettings()
        await model.convertSavedChannels()
        XCTAssertNil(model.refusedChange)
        let saved: AppSettings = try await persistence.load(from: settingsFile)
        XCTAssertEqual(saved.startupStreamID, "7")
    }

    func testDeleteAllMyDataRemovesTheRecordAndTheCopy() async throws {
        #if os(iOS)
        for file in [recordFile, favoritesCopy] { try await persistence.save(["x"], to: file) }
        let manager = await load([])
        await DataDeletionService.deleteAllData(settingsViewModel: settingsModel(manager), providerManager: manager)
        for file in [recordFile, favoritesCopy] {
            let exists = await persistence.fileExists(file)
            XCTAssertFalse(exists, file)
        }
        #endif
    }

    // MARK: - Size

    func testLargePlaylists() async throws {
        let favorites = (0..<500).map { String($0 * 40 + 20_000) }
        try await persistence.save(favorites, to: Keys.favorites)
        servers = [first.id: (0..<20_000).map { channel(String($0), "one", address: "one/\($0)") },
                   second.id: (0..<40_000).map { channel(String($0), "two", address: "two/\($0)") }]
        let start = Date()
        let manager = await load([first, second])
        XCTAssertLessThan(Date().timeIntervalSince(start), 20) // about 0.3 s; quadratic work takes minutes
        XCTAssertEqual(manager.channels.count, 60_000)
        XCTAssertEqual(manager.favoriteChannels.count, 500)
        await assertFavorites(favorites.map { "\(second.id.uuidString):\($0)" })
    }

    // MARK: - Helpers

    private func load(_ accounts: [Provider]) async -> ProviderManager {
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: settingsFile,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }), store: .inMemory()
        )
        manager.sxmChannelMatcher = { _, _ in }
        manager.providerChannelLoader = { [unowned self] provider in
            guard let sent = servers[provider.id] ?? nil else { throw Offline() }
            return sent
        }
        manager.providers = accounts
        await manager.loadChannels()
        return manager
    }

    private func settings(startup: String, station: String, _ account: String) -> AppSettings {
        AppSettings(
            startupStreamID: startup,
            carPlayReconnectSpecificChannel: CarPlayResumeChannel(channelID: station, providerName: account)
        )
    }

    private func settingsModel(
        _ manager: ProviderManager, saver: SettingsViewModel.SettingsSaver? = nil
    ) -> SettingsViewModel {
        SettingsViewModel(
            audioPlayer: .shared, providerManager: manager, settingsFilename: settingsFile,
            automaticallyLoad: false, settingsSaver: saver
        )
    }

    private func assertFavorites(_ expected: [String], line: UInt = #line) async {
        let saved: [String]? = try? await persistence.load(from: Keys.favorites)
        XCTAssertEqual(saved, expected, line: line)
    }

    private func channels(_ server: String, _ numbers: Int...) -> [Channel] {
        numbers.map { channel(String($0), "\(server) \($0)", address: "\(server)/\($0)") }
    }

    private func channel(_ id: String, _ name: String, address: String, group: String = "G") -> Channel {
        Channel(id: id, name: name, streamURL: Self.url(address), group: group)
    }

    private nonisolated static func url(_ path: String) -> URL { URL(string: "http://example.com/\(path)")! }

    private nonisolated static func xtream(_ user: String) -> Provider.ProviderType {
        .xtreamCodes(host: url(""), username: user, password: "p")
    }

    private func setReadable(_ readable: Bool, _ file: String) async throws {
        let path = await persistence.baseDirectoryURL().appendingPathComponent(file).path
        let permissions: Int = readable ? 0o600 : 0
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
    }

    private func setWritable(_ writable: Bool, _ folder: URL) throws {
        let permissions: Int = writable ? 0o755 : 0o555
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder.path)
    }
}
