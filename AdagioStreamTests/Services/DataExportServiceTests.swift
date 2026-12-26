import XCTest
@testable import AdagioStream

/// beads_mobilemusic-gnm.3: the export has no importer (write-only data
/// portability dump), so addresses carrying credentials are redacted.
final class DataExportServiceTests: XCTestCase {
    func testExportedM3UURLDropsCredentials() {
        let q = DataExportService.exportableAddress("http://h.example:8080/get.php?username=alice&password=sesame&type=m3u")
        XCTAssertFalse(q.contains("alice"))
        XCTAssertFalse(q.contains("sesame"))
        XCTAssertTrue(q.contains("h.example:8080"))
        let u = DataExportService.exportableAddress("https://bob:hunter2@h.example/list.m3u")
        XCTAssertFalse(u.contains("bob"))
        XCTAssertFalse(u.contains("hunter2"))
        let p = DataExportService.exportableAddress("http://h.example:8080/movie/alice/sesame/42.mkv")
        XCTAssertFalse(p.contains("alice"))
        XCTAssertFalse(p.contains("sesame"))
    }

    func testAnExportedAddressKeepsOnlyServerAndStreamNumber() {
        XCTAssertEqual(DataExportService.exportableAddress("https://cdn.example.com/lists/radio.m3u"),
                       "https://cdn.example.com/***")
    }

    /// beads_mobilemusic-1l6h: no password, token or login inside an address, in servers, playlists and loved songs.
    /// An account's user name is still exported on its own (parity-59e); this test doesn't cover that.
    @MainActor
    func testTheExportHoldsNoPasswordOrTokenInAnAddress() async throws {
        let persistence = PersistenceService.shared
        let files = [Constants.StorageKeys.customPlaylists, Constants.StorageKeys.savedSongs]
        func clear() async { for file in files { await persistence.delete(file) } }
        await clear()
        func url(_ text: String) throws -> URL { try XCTUnwrap(URL(string: text)) }
        let entry = CustomPlaylistEntry(
            name: "Jazz", streamURL: try url("http://tv.example:8080/live/erin/pw5/12.ts"),
            logoURL: try url("http://logo.example/a.png?token=tok999"), sourceChannelID: "12")
        let plain = CustomPlaylistEntry(name: "Plain", streamURL: try url("https://radio.example/a%20b/jazz.mp3"))
        let playlist = CustomPlaylist(name: "Mine", groups: [CustomPlaylistGroup(name: "G", entries: [entry, plain])])
        let song = SavedSong(trackID: "t", title: "Song", artists: ["A"], artworkURLString: "https://art.example/600x600bb.jpg",
                             channelName: "C", channelLogoURLString: "http://erin:pw5@logo.example/b.png")
        try await persistence.save([playlist], to: files[0])
        try await persistence.save([song], to: files[1])

        let host = try url("http://erin:pw5@server.example:8080")
        let accounts = [
            Provider(name: "X", type: .xtreamCodes(host: host, username: "x", password: "pw6")),
            Provider(name: "S", type: .subsonic(host: host, username: "x", password: "pw6")),
            Provider(name: "B", type: .audiobookshelf(host: host, username: "x", password: "pw6")),
            Provider(name: "M", type: .m3u(url: try url("http://list.example/get.php?username=erin&password=pw5"), epgURL: nil)),
        ]
        let stored = try JSONEncoder().encode(accounts)
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: "data-export-tests-settings.json",
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: ProviderStore(read: { stored }, save: { _ in }))
        await manager.loadProviders()
        let data = try await DataExportService.exportAll(providerManager: manager, persistence: persistence)
        let file = try DataExportService.writeExportFile(data)
        let json = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "\\/", with: "/")
        try? FileManager.default.removeItem(at: file)
        await clear()

        for secret in ["erin", "pw5", "pw6", "tok999"] { XCTAssertFalse(json.contains(secret), secret) }
        XCTAssertEqual(data.providers.map(\.serverURL), Array(repeating: "http://***@server.example:8080", count: 3)
            + ["http://list.example/***?***"])
        // What a later import needs to find the channel again.
        let kept = data.customPlaylists[0].groups[0].entries
        XCTAssertEqual(kept[0].streamURL.absoluteString, "http://tv.example:8080/***/12.ts")
        XCTAssertEqual(kept[0].sourceChannelID, "12")
        XCTAssertEqual(kept[1].streamURL.absoluteString, "https://radio.example/***")
        XCTAssertEqual(data.savedSongs[0].artworkURLString, "https://art.example/***")
        XCTAssertEqual(data.savedSongs[0].id, song.id)
    }

    /// beads_mobilemusic-gyx9 (channel-ID spec, Q1): old M3U IDs that were not moved hash a login, so the
    /// export leaves them out: favourites, the startup stream, the CarPlay station and playlist entries.
    @MainActor
    func testTheExportLeavesOutOldM3UIDs() async throws {
        let persistence = PersistenceService.shared
        let keys = Constants.StorageKeys.self
        let files = [keys.favorites, keys.settings, keys.customPlaylists]
        func clear() async { for file in files { await persistence.delete(file, keepingCopy: false) } }
        await clear()
        let old = "c3e50abc-d4d8-36ec-8bc0-86344c6b30a0"
        let scoped = "0F3C2B4E-8A6D-4C1B-9E7F-2D5A6B7C8D9E:" + old
        let kept = ["m3u2-7154ef3cf5ff759b277311f540abbf07", "12", "espn", "0F3C2B4E-8A6D-4C1B-9E7F-2D5A6B7C8D9E:12"]
        try await persistence.save([old, scoped, old + "#2"] + kept, to: keys.favorites)
        try await persistence.save(AppSettings(
            startupStreamID: scoped, carPlayReconnectSpecificChannel: CarPlayResumeChannel(channelID: old, providerName: "M")
        ), to: keys.settings)
        let entries = [old, "12"].map {
            CustomPlaylistEntry(name: "E", streamURL: URL(string: "http://h.example/1")!, sourceChannelID: $0)
        }
        try await persistence.save([CustomPlaylist(name: "P", groups: [CustomPlaylistGroup(name: "G", entries: entries)])],
                                   to: keys.customPlaylists)
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: "data-export-tests-settings.json",
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: ProviderStore(read: { try JSONEncoder().encode([Provider]()) }, save: { _ in }))
        await manager.loadProviders()
        let data = try await DataExportService.exportAll(providerManager: manager, persistence: persistence)
        await clear()

        XCTAssertEqual(data.favorites, kept)
        XCTAssertNil(data.settings.startupStreamID)
        XCTAssertNil(data.settings.carPlayReconnectSpecificChannel)
        XCTAssertEqual(data.customPlaylists[0].groups[0].entries.map(\.sourceChannelID), [nil, "12"])
    }

    /// beads_mobilemusic-j43s: a name an older build saved with its login is exported renamed, even when the
    /// export reads the file before (or after a failed) rename on load.
    @MainActor
    func testTheExportHoldsNoLoginInAnOldEntryName() async throws {
        let persistence = PersistenceService.shared
        let file = Constants.StorageKeys.customPlaylists
        await persistence.delete(file)
        let address = "http://dave:pw7secret@tv.example/live/1.ts"
        let entries = [CustomPlaylistEntry(name: address, streamURL: try XCTUnwrap(URL(string: address))),
                       CustomPlaylistEntry(name: "Radio pw7secret", streamURL: try XCTUnwrap(URL(string: address)))]
        try await persistence.save([CustomPlaylist(name: "Mine", groups: [CustomPlaylistGroup(name: "G", entries: entries)])],
                                   to: file)
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: "data-export-tests-settings.json",
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: ProviderStore(read: { nil }, save: { _ in }))
        await manager.loadProviders()
        let data = try await DataExportService.exportAll(providerManager: manager, persistence: persistence)
        let json = String(decoding: try JSONEncoder().encode(data), as: UTF8.self)
        let saved: [CustomPlaylist]? = try await persistence.stored(in: file)
        await persistence.delete(file)

        for secret in ["dave", "pw7secret"] { XCTAssertFalse(json.contains(secret), secret) }
        XCTAssertEqual(data.customPlaylists[0].groups[0].entries.map(\.name), ["tv.example", "tv.example"])
        XCTAssertEqual(saved?.first?.groups.first?.entries.map(\.name), entries.map(\.name), "an export doesn't change the saved file")
        XCTAssertEqual(data.customPlaylists[0].groups[0].entries.map(\.id), entries.map(\.id))
    }

    /// beads_mobilemusic-879a: a song loved on a shared stream an older build named with its address keeps that
    /// name as its channel name; the export leaves the login out of it, and the saved file is not changed.
    @MainActor
    func testTheExportHoldsNoLoginInALovedSongsChannelName() async throws {
        let persistence = PersistenceService.shared
        let file = Constants.StorageKeys.savedSongs
        await persistence.delete(file)
        let songs = [SavedSong(trackID: "t1", title: "Song", artists: ["A"], artworkURLString: nil,
                               channelName: "http://dave:pw7secret@tv.example/live/1.ts", channelLogoURLString: nil),
                     SavedSong(trackID: "t2", title: "Song", artists: ["A"], artworkURLString: nil,
                               channelName: "Hits 1", channelLogoURLString: nil)]
        try await persistence.save(songs, to: file)
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: "data-export-tests-settings.json",
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: ProviderStore(read: { nil }, save: { _ in }))
        await manager.loadProviders()
        let data = try await DataExportService.exportAll(providerManager: manager, persistence: persistence)
        let json = String(decoding: try JSONEncoder().encode(data), as: UTF8.self)
        let saved: [SavedSong]? = try await persistence.stored(in: file)
        await persistence.delete(file)

        for secret in ["dave", "pw7secret"] { XCTAssertFalse(json.contains(secret), secret) }
        XCTAssertEqual(data.savedSongs.map(\.channelName), ["tv.example", "Hits 1"])
        XCTAssertEqual(saved?.map(\.channelName), songs.map(\.channelName), "an export doesn't change the saved file")
    }

    /// beads_mobilemusic-x1mr: Foundation reads http://bob:12/ss@h.example/x as host "bob", port 12, no login.
    @MainActor
    func testTheExportHoldsNoLoginFoundationReadsAsHostAndPort() async throws {
        let persistence = PersistenceService.shared
        let file = Constants.StorageKeys.customPlaylists
        await persistence.delete(file)
        let url = try XCTUnwrap(URL(string: "http://dave:7777/ss@tv.example/x"))
        let entries = [CustomPlaylistEntry(name: "Radio dave:7777/ss", streamURL: url),
                       CustomPlaylistEntry(name: "Radio 7777/ss", streamURL: url)]
        try await persistence.save([CustomPlaylist(name: "Mine", groups: [CustomPlaylistGroup(name: "G", entries: entries)])],
                                   to: file)
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: "data-export-tests-settings.json",
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: ProviderStore(read: { nil }, save: { _ in }))
        await manager.loadProviders()
        let data = try await DataExportService.exportAll(providerManager: manager, persistence: persistence)
        let json = String(decoding: try JSONEncoder().encode(data), as: UTF8.self)
        await persistence.delete(file)

        for secret in ["dave", "7777"] { XCTAssertFalse(json.contains(secret), secret) }
        XCTAssertEqual(data.customPlaylists[0].groups[0].entries.map(\.name), ["Shared Stream", "Shared Stream"])
    }
}
