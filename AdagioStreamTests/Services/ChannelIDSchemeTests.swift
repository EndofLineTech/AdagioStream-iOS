import XCTest
@testable import AdagioStream

/// beads_mobilemusic-gyx9: login-free IDs for M3U channels without a tvg-id, and the move of saved
/// IDs to them. The spec is docs/design/channel-id-scheme.md; the fixtures are shared with Android.
@MainActor
final class ChannelIDSchemeTests: XCTestCase {
    private typealias Keys = Constants.StorageKeys
    private let persistence = PersistenceService.shared
    private let settingsFile = "channel-id-scheme-tests-settings.json"
    private struct Offline: Error {}

    // MARK: - Section 7 fixtures

    private let fixtures: [(name: String, address: String, key: String, id: String)] = [
        ("BBC One", "http://example.com:8080/live/alice/s3cret/12345.ts", "example.com:8080/12345.ts", "m3u2-7154ef3cf5ff759b277311f540abbf07"),
        ("BBC One", "http://example.com:8080/live/alice/n3wPass/12345.ts", "example.com:8080/12345.ts", "m3u2-7154ef3cf5ff759b277311f540abbf07"),
        ("BBC One", "http://example.com:8080/alice/s3cret/12345", "example.com:8080/12345", "m3u2-b3c25bd68bee642f8f03e4d654d5c73b"),
        ("Jazz FM", "http://Example.COM/get.php?username=alice&password=s3cret&stream=7", "example.com/get.php", "m3u2-479717e6cde055887d2f82a1923bbeaf"),
        ("Jazz FM", "https://example.com/get.php?username=alice&password=other&stream=7", "example.com/get.php", "m3u2-479717e6cde055887d2f82a1923bbeaf"),
        ("Radio X", "https://alice:s3cret@radio.example.org:8443/stream.mp3", "radio.example.org:8443/stream.mp3", "m3u2-1fefbb1ad5fee620fbe6470c298308ee"),
        ("Radio X", "https://radio.example.org:8443/stream.mp3", "radio.example.org:8443/stream.mp3", "m3u2-1fefbb1ad5fee620fbe6470c298308ee"),
        ("CDN News", "https://cdn.example.net/hls/tok_abc123/index.m3u8?token=XYZ&expires=1#t=0", "cdn.example.net/index.m3u8", "m3u2-74fcbfa414280a6e72ef6a7cdcea911e"),
        ("Bare", "http://radio.example.org:8000", "radio.example.org:8000/", "m3u2-634a1ba32d82d47998cc05d53cb53313"),
        ("Slash", "  http://radio.example.org/live/  ", "radio.example.org/", "m3u2-6852dc93618c6b66e62ddee644e57769"),
        ("Ö1 Klassik", "http://ice.example.at/oe1.mp3", "ice.example.at/oe1.mp3", "m3u2-063c1dd9effa755867934363fe974caa"),
    ]

    /// AC1, fixtures 1 to 11.
    func testFixtureKeysAndIDs() {
        for (number, fixture) in fixtures.enumerated() {
            XCTAssertEqual(M3UParser.addressKey(fixture.address), fixture.key, "#\(number + 1)")
            XCTAssertEqual(M3UParser.channelID(name: fixture.name, address: fixture.address), fixture.id, "#\(number + 1)")
        }
    }

    /// AC1, fixture 12, on the parser: twins keep playlist order.
    func testTwinsOnTwoLoginsAreCountedInPlaylistOrder() {
        let channels = M3UParser.parse(content: """
            #EXTM3U
            #EXTINF:-1,News
            http://example.com:8080/live/alice/p1/5.ts
            #EXTINF:-1,News
            http://example.com:8080/live/bob/p2/5.ts
            """)
        XCTAssertEqual(M3UParser.addressKey("http://example.com:8080/live/bob/p2/5.ts"), "example.com:8080/5.ts")
        XCTAssertEqual(channels.map(\.id), ["m3u2-b1092e8be1f0322b44e12cc0fc992757", "m3u2-b1092e8be1f0322b44e12cc0fc992757#2"])
    }

    /// The parser feeds the same address the fixtures use, spaces included (#10).
    func testTheParserUsesTheFixtureIDs() {
        let channels = M3UParser.parse(content: "#EXTINF:-1,Slash\n  http://radio.example.org/live/  \n#EXTINF:-1 tvg-name=\"Ö1 Klassik\",Oe1\nhttp://ice.example.at/oe1.mp3")
        XCTAssertEqual(channels.map(\.id), ["m3u2-6852dc93618c6b66e62ddee644e57769", "m3u2-063c1dd9effa755867934363fe974caa"])
    }

    /// AC6.
    func testNoKeyHoldsALoginOrToken() {
        let addresses = fixtures.map(\.address) + ["http://example.com:8080/live/alice/p1/5.ts", "http://example.com:8080/live/bob/p2/5.ts"]
        for address in addresses {
            let key = M3UParser.addressKey(address)
            for secret in ["alice", "s3cret", "n3wPass", "token", "XYZ"] {
                XCTAssertFalse(key.contains(secret), "\(key) holds \(secret)")
            }
        }
    }

    /// The legacy fixtures: what the current release produces, kept in memory for the move only.
    func testTheOldIDIsStillMadeButNeverStored() throws {
        let channels = M3UParser.parse(content: Self.playlist(password: "s3cret") + "\n" + Self.playlist(password: "n3wPass"))
        XCTAssertEqual(channels.map(\.legacyID), [Self.old1, "6c759b9a-e772-3f2b-a0e7-b6915ea133d8"])
        XCTAssertEqual(channels.map(\.id), [Self.new1, Self.new1 + "#2"])
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(channels), encoding: .utf8))
        XCTAssertFalse(json.contains(Self.old1))
        XCTAssertFalse(json.contains("legacy"))
    }

    /// AC7: tvg-id channels, their twins included, keep their IDs and have no old one.
    func testTvgIDChannelsAreUnchanged() {
        let channels = M3UParser.parse(content: """
            #EXTINF:-1 tvg-id="espn",A
            http://example.com/live/alice/s3cret/1.ts
            #EXTINF:-1 tvg-id="espn",B
            http://example.com/live/alice/s3cret/2.ts
            #EXTINF:-1,BBC One
            http://example.com:8080/live/alice/s3cret/12345.ts
            """)
        XCTAssertEqual(channels.map(\.id), ["espn", "espn#2", Self.new1])
        XCTAssertEqual(channels.map(\.legacyID), [nil, nil, Self.old1])
    }

    // MARK: - The map and the rewrite (section 3, steps 2 and 3)

    func testTheRewriteKeepsOrderAndUnknownKeysAndCollapsesOnlyItsOwnDuplicates() {
        let moved = ["L1": "N1", "L2": "N2"]
        XCTAssertEqual(ProviderManager.moving(["x", "L1", "y", "x"], moved), ["x", "N1", "y", "x"])
        XCTAssertEqual(ProviderManager.moving(["N1", "L1", "z"], moved), ["N1", "z"])
        XCTAssertEqual(ProviderManager.moving(["L1", "z", "N1"], moved), ["N1", "z"])
        XCTAssertEqual(ProviderManager.moving(["N1", "z"], moved), ["N1", "z"])
    }

    func testABareOldIDMovesOnlyWhenEveryAccountAgrees() {
        func channel(_ id: String, old: String) -> Channel {
            var channel = Channel(id: id, name: "n", streamURL: URL(string: "http://h/1")!)
            channel.legacyID = old
            return channel
        }
        let scope = "A:"
        let moved = ProviderManager.movedIDs([
            (prefix: "", channels: [channel("N1", old: "L1"), channel("N2#2", old: "L2")]),
            (prefix: scope, channels: [channel("N1", old: "L1"), channel("N2", old: "L2"), Channel(id: "7", name: "x", streamURL: URL(string: "http://h/7")!)]),
        ])
        // The unprefixed account's own map is bare; the bare rule adds nothing that disagrees.
        XCTAssertEqual(moved, ["L1": "N1", "L2": "N2#2", "A:L1": "A:N1", "A:L2": "A:N2"])
        let scopedOnly = ProviderManager.movedIDs([
            (prefix: scope, channels: [channel("N1", old: "L1"), channel("N2", old: "L2")]),
            (prefix: "B:", channels: [channel("N2#2", old: "L2")]),
        ])
        XCTAssertEqual(scopedOnly, ["A:L1": "A:N1", "A:L2": "A:N2", "B:L2": "B:N2#2", "L1": "N1"])
    }

    // MARK: - Migration through a load

    /// The spec's migration test, for the unprefixed account and for a scoped one.
    func testOldFavouritesMoveAndUnknownKeysStay() async throws {
        let first = Self.m3u("First"), second = Self.m3u("Second")
        servers = [first.id: Self.playlist(password: "s3cret"), second.id: Self.playlist(password: "n3wPass")]
        let setup = await load([first, second])
        let secondsID = try XCTUnwrap(setup.channels.first { $0.providerID == second.id }?.id)
        let scope = try XCTUnwrap(Channel.scope(ofSaved: secondsID)).uuidString + ":"

        try await persistence.save([Self.old1, "unknown", scope + "6c759b9a-e772-3f2b-a0e7-b6915ea133d8"], to: Keys.favorites)
        let manager = await load([first, second])
        await assertFavorites([Self.new1, "unknown", scope + Self.new1])
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [Self.new1, scope + Self.new1])
    }

    /// AC2 and AC3: every store moves, then a password change keeps it all, and a second load writes nothing.
    func testEveryStoreMovesAndAPasswordChangeKeepsThem() async throws {
        let account = Self.m3u("Mine")
        servers = [account.id: Self.playlist(password: "s3cret")]
        try await persistence.save([Self.old1, "unknown"], to: Keys.favorites)
        try await persistence.save(settings(Self.old1), to: settingsFile)
        LastPlayedItem.channel(id: Self.old1, providerName: "Mine").save()
        UserDefaults.standard.set(Self.old1, forKey: "lastPlayedChannelID")
        let entry = CustomPlaylistEntry(name: "BBC", streamURL: URL(string: "http://example.com/x")!, sourceChannelID: Self.old1)
        let other = CustomPlaylistEntry(name: "Other", streamURL: URL(string: "http://example.com/y")!, sourceChannelID: "unknown")
        playlists = [CustomPlaylist(name: "P", groups: [CustomPlaylistGroup(name: "G", entries: [entry, other])])]

        let (manager, model) = await loadWithSettings([account])
        await assertFavorites([Self.new1, "unknown"])
        let stored: AppSettings? = try await persistence.load(from: settingsFile)
        XCTAssertEqual(stored?.startupStreamID, Self.new1)
        XCTAssertEqual(stored?.carPlayReconnectSpecificChannel?.channelID, Self.new1)
        XCTAssertEqual(model.settings.startupStreamID, Self.new1)
        XCTAssertEqual(model.settings.carPlayReconnectSpecificChannel?.channelID, Self.new1)
        XCTAssertEqual(LastPlayedItem.load(), .channel(id: Self.new1, providerName: "Mine"))
        XCTAssertEqual(UserDefaults.standard.string(forKey: "lastPlayedChannelID"), Self.new1)
        XCTAssertEqual(playlistSaves.last?[0].groups[0].entries.map(\.sourceChannelID), [Self.new1, "unknown"])

        // The password changes: everything still resolves, and nothing is written again.
        servers[account.id] = Self.playlist(password: "n3wPass")
        let saves = (settings: settingsSaves, playlists: playlistSaves.count)
        let favouritesDate = try await modified(Keys.favorites)
        await manager.loadChannels()
        await manager.loadChannels()
        // "Other" was copied from the starred "unknown": one favourite, as on Android (beads_mobilemusic-bj26).
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [Self.new1, other.id.uuidString])
        XCTAssertEqual(manager.channel(savedAs: model.settings.startupStreamID ?? "")?.id, Self.new1)
        XCTAssertEqual(manager.channel(savedAs: Self.new1, account: "Mine")?.id, Self.new1)
        XCTAssertEqual(settingsSaves, saves.settings)
        XCTAssertEqual(playlistSaves.count, saves.playlists)
        let favouritesDateAfter = try await modified(Keys.favorites)
        XCTAssertEqual(favouritesDateAfter, favouritesDate)
        await assertFavorites([Self.new1, "unknown"])
    }

    /// A copy read before the move (CarPlay reads the settings once) still finds its channel.
    /// Also after a later load, and only for IDs that were stored: a big playlist costs no memory.
    func testAnOldIDHeldInMemoryStillResolves() async throws {
        let account = Self.m3u("Mine")
        servers = [account.id: Self.playlist(password: "s3cret") + "\n#EXTINF:-1,Other\nhttp://example.com:8080/live/alice/s3cret/7.ts"]
        try await persistence.save(settings(Self.old1), to: settingsFile)
        let (manager, _) = await loadWithSettings([account])
        await manager.loadChannels()
        XCTAssertEqual(manager.channel(savedAs: Self.old1)?.id, Self.new1)
        XCTAssertEqual(manager.channel(savedAs: Self.old1, account: "Mine")?.id, Self.new1)
        XCTAssertEqual(manager.movedIDs, [Self.old1: Self.new1])
    }

    /// The ID record is stored first; when it can't be, no other store changes.
    func testAnIDRecordThatCannotBeStoredLeavesEveryStoreAlone() async throws {
        let account = Self.m3u("Mine")
        servers = [account.id: Self.playlist(password: "s3cret")]
        try await persistence.save([Self.old1], to: Keys.favorites) // an older ID: the move changes the record
        try await persistence.save(settings(Self.old1), to: settingsFile)
        LastPlayedItem.channel(id: Self.old1, providerName: "Mine").save()
        UserDefaults.standard.set(Self.old1, forKey: "lastPlayedChannelID")
        let entry = CustomPlaylistEntry(name: "BBC", streamURL: URL(string: "http://example.com/x")!, sourceChannelID: Self.old1)
        playlists = [CustomPlaylist(name: "P", groups: [CustomPlaylistGroup(name: "G", entries: [entry])])]
        // Read and stored at the start of the load; a folder in its place then makes the next save fail.
        duringLoad = { [persistence] in
            let record = await persistence.baseDirectoryURL().appendingPathComponent(Keys.channelIDs)
            try? FileManager.default.removeItem(at: record)
            try? FileManager.default.createDirectory(at: record, withIntermediateDirectories: false)
            try? Data().write(to: record.appendingPathComponent("x"))
        }

        let (manager, model) = await loadWithSettings([account])
        await assertFavorites([Self.old1])
        XCTAssertEqual(settingsSaves, 0)
        XCTAssertEqual(model.settings.startupStreamID, Self.old1)
        XCTAssertEqual(LastPlayedItem.load(), .channel(id: Self.old1, providerName: "Mine"))
        XCTAssertEqual(UserDefaults.standard.string(forKey: "lastPlayedChannelID"), Self.old1)
        XCTAssertTrue(playlistSaves.isEmpty)
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [Self.new1], "still shown, through memory")
    }

    /// PO ruling on Q1: an export before the first good load leaves out old IDs too; the store keeps them.
    func testAnExportBeforeTheFirstGoodLoadLeavesOutOldIDs() async throws {
        let account = Self.m3u("Mine")
        servers = [account.id: nil]
        try await persistence.save([Self.old1, "unknown"], to: Keys.favorites)
        let manager = await load([account])
        let data = try await DataExportService.exportAll(providerManager: manager, persistence: persistence)
        XCTAssertEqual(data.favorites.map(\.channelName), ["unknown"])
        await assertFavorites([Self.old1, "unknown"])
    }

    /// Delete All My Data while a move is saving: the save it started must not bring the file back.
    func testDeleteAllDuringAMoveBringsNothingBack() async throws {
        let files = [Keys.settings, Keys.customPlaylists]
        func clearFiles() async { for file in files { await persistence.delete(file, keepingCopy: false) } }
        addTeardownBlock { await clearFiles() }
        for gated in files {
            await clear()
            await clearFiles()
            let account = Self.m3u("Mine")
            servers = [account.id: Self.playlist(password: "s3cret")]
            try await persistence.save(settings(Self.old1), to: Keys.settings)
            let entry = CustomPlaylistEntry(name: "BBC", streamURL: URL(string: "http://example.com/x")!, sourceChannelID: Self.old1)
            playlists = [CustomPlaylist(name: "P", groups: [CustomPlaylistGroup(name: "G", entries: [entry])])]
            let gate = Gate()
            let manager = manager([account], settingsFile: Keys.settings) { [persistence] in
                if gated == Keys.customPlaylists { await gate.wait() }
                try await persistence.save($0, to: Keys.customPlaylists)
            }
            let model = SettingsViewModel(
                audioPlayer: .shared, providerManager: manager, settingsFilename: Keys.settings, automaticallyLoad: false,
                settingsSaver: { [persistence] settings, file in
                    if gated == Keys.settings { await gate.wait() }
                    try await persistence.save(settings, to: file)
                })
            await model.loadSettings()

            let load = Task { await manager.loadChannels() }
            for _ in 0..<500 where !gate.isEntered { try await Task.sleep(for: .milliseconds(10)) }
            guard gate.isEntered else {
                XCTFail("no save held in \(gated)")
                gate.open()
                await load.value
                continue
            }
            let delete = Task { await DataDeletionService.deleteAllData(settingsViewModel: model, providerManager: manager) }
            try await Task.sleep(for: .seconds(1))
            gate.open()
            await delete.value
            await load.value
            for file in files {
                let exists = await persistence.fileExists(file)
                XCTAssertFalse(exists, "\(file) came back, save held in \(gated)")
            }
        }
    }

    /// AC4: a crash left some stores moved. The next load finishes the rest, without duplicates or loss.
    func testALoadAfterACrashFinishesWithoutDuplicates() async throws {
        let account = Self.m3u("Mine")
        servers = [account.id: Self.playlist(password: "s3cret")]
        try await persistence.save([Self.new1, "unknown", Self.old1], to: Keys.favorites)
        try await persistence.save(settings(Self.new1), to: settingsFile)
        let (manager, _) = await loadWithSettings([account])
        await assertFavorites([Self.new1, "unknown"])
        XCTAssertEqual(settingsSaves, 0)
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [Self.new1])
    }

    /// AC5: a failed, empty or unreadable load writes nothing; unmapped old keys survive 10 loads.
    func testFailedEmptyAndUnreadableLoadsWriteNothing() async throws {
        let account = Self.m3u("Mine")
        let saved = [Self.old1, "unknown"]
        try await persistence.save(saved, to: Keys.favorites)
        try await persistence.save(settings(Self.old1), to: settingsFile)
        LastPlayedItem.channel(id: Self.old1, providerName: "Mine").save()

        servers = [account.id: nil]
        _ = await loadWithSettings([account])
        servers = [account.id: "#EXTM3U\nnot a playlist"]
        _ = await loadWithSettings([account])
        // Another playlist: nothing maps the old key.
        servers = [account.id: "#EXTINF:-1,Other\nhttp://other.example/1.ts"]
        for _ in 1...10 { _ = await loadWithSettings([account]) }
        await assertFavorites(saved)
        XCTAssertEqual(settingsSaves, 0)
        XCTAssertEqual(LastPlayedItem.load(), .channel(id: Self.old1, providerName: "Mine"))

        // Unreadable favourites are not written, even when the playlist maps them.
        servers = [account.id: Self.playlist(password: "s3cret")]
        try await setReadable(false, Keys.favorites)
        _ = await load([account])
        try await setReadable(true, Keys.favorites)
        await assertFavorites(saved)
    }

    /// IDs saved before scopes (`olderIDs`) move by the bare rule while the unprefixed account fails,
    /// and still show the other account's channel.
    func testOlderIDsMoveByTheBareRule() async throws {
        let first = Self.m3u("First"), second = Self.m3u("Second")
        try await persistence.save([Self.old1], to: Keys.favorites)
        servers = [first.id: nil, second.id: Self.playlist(password: "s3cret")]
        let manager = await load([first, second])
        await assertFavorites([Self.new1])
        XCTAssertEqual(manager.favoriteChannels.map(\.sourceID), [Self.new1])
        XCTAssertEqual(manager.favoriteChannels.first?.providerID, second.id)
        let record: ChannelIDRecord = try await persistence.load(from: Keys.channelIDs)
        XCTAssertEqual(record.olderIDs, [Self.new1])
    }

    // MARK: - Helpers

    private static let old1 = "c3e50abc-d4d8-36ec-8bc0-86344c6b30a0"
    private static let new1 = "m3u2-7154ef3cf5ff759b277311f540abbf07"

    /// What each account's server sends; nil fails.
    private var servers: [UUID: String?] = [:]
    private var playlists: [CustomPlaylist] = []
    private var playlistSaves: [[CustomPlaylist]] = []
    private var settingsSaves = 0
    /// Runs once, while the next load waits for a server.
    private var duringLoad: (() async -> Void)?

    /// Holds a save until opened.
    @MainActor private final class Gate {
        private(set) var isEntered = false
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?
        func wait() async {
            isEntered = true
            guard !isOpen else { return }
            await withCheckedContinuation { waiter = $0 }
        }
        func open() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }

    override func setUp() async throws {
        await clear()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ChannelIDSchemeTests"))
        LastPlayedItem.defaults = defaults
        ChannelIDRecord.defaults = defaults
    }

    override func tearDown() async throws {
        await clear()
        LastPlayedItem.defaults = .standard
        ChannelIDRecord.defaults = .standard
    }

    private func clear() async {
        // A test puts a folder in the record's place.
        let record = await persistence.baseDirectoryURL().appendingPathComponent(Keys.channelIDs)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: record.path)
        try? FileManager.default.removeItem(at: record)
        for file in [Keys.favorites, Keys.enabledGroups, Keys.favoriteGroups, Keys.channelIDs, settingsFile] {
            try? await setReadable(true, file)
            await persistence.delete(file, keepingCopy: false)
        }
        await persistence.deleteSetAsideFiles()
        UserDefaults().removePersistentDomain(forName: "ChannelIDSchemeTests")
        UserDefaults.standard.removeObject(forKey: "lastPlayedChannelID")
    }

    private static func playlist(password: String) -> String {
        "#EXTINF:-1,BBC One\nhttp://example.com:8080/live/alice/\(password)/12345.ts"
    }

    private static func m3u(_ name: String) -> Provider {
        Provider(name: name, type: .m3u(url: URL(string: "http://\(name.lowercased()).example/list.m3u")!, epgURL: nil))
    }

    private func settings(_ id: String) -> AppSettings {
        AppSettings(startupStreamID: id, carPlayReconnectSpecificChannel: CarPlayResumeChannel(channelID: id, providerName: "Mine"))
    }

    private func manager(
        _ accounts: [Provider], settingsFile: String? = nil, playlistSaver: CustomPlaylistManager.PlaylistSaver? = nil
    ) -> ProviderManager {
        let customPlaylists = CustomPlaylistManager(
            playlistLoader: { [unowned self] in playlists },
            playlistSaver: playlistSaver ?? { [unowned self] in playlistSaves.append($0) })
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: settingsFile ?? self.settingsFile,
            customPlaylistManager: customPlaylists, store: .inMemory())
        manager.sxmChannelMatcher = { _, _ in }
        manager.providerChannelLoader = { [unowned self] provider in
            let action = duringLoad
            duringLoad = nil
            await action?()
            guard let sent = servers[provider.id] ?? nil else { throw Offline() }
            return M3UParser.parse(content: sent)
        }
        manager.providers = accounts
        return manager
    }

    private func load(_ accounts: [Provider]) async -> ProviderManager {
        let manager = manager(accounts)
        await manager.loadChannels()
        return manager
    }

    private func loadWithSettings(_ accounts: [Provider]) async -> (ProviderManager, SettingsViewModel) {
        let manager = manager(accounts)
        let model = SettingsViewModel(
            audioPlayer: .shared, providerManager: manager, settingsFilename: settingsFile, automaticallyLoad: false,
            settingsSaver: { [unowned self] settings, file in
                settingsSaves += 1
                try await PersistenceService.shared.save(settings, to: file)
            })
        await model.loadSettings()
        await manager.loadChannels()
        return (manager, model)
    }

    private func assertFavorites(_ expected: [String], line: UInt = #line) async {
        let saved: [String]? = try? await persistence.load(from: Keys.favorites)
        XCTAssertEqual(saved, expected, line: line)
    }

    private func modified(_ file: String) async throws -> Date? {
        let path = await persistence.baseDirectoryURL().appendingPathComponent(file).path
        return try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
    }

    private func setReadable(_ readable: Bool, _ file: String) async throws {
        let path = await persistence.baseDirectoryURL().appendingPathComponent(file).path
        try FileManager.default.setAttributes([.posixPermissions: readable ? 0o600 : 0], ofItemAtPath: path)
    }
}
