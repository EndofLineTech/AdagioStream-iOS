import XCTest
import GRDB
@testable import AdagioStream

/// Part A of the offline library spec: details stored for downloaded music.
@MainActor
final class OfflineDetailsTests: XCTestCase {

    private func track(
        _ id: String = "t1", album: String = "alb-1", artistId: String = "art-1",
        title: String = "Song", artist: String? = "Band"
    ) -> Track {
        Track(id: id, albumId: album, artistId: artistId, title: title, artist: artist,
              trackNumber: 3, duration: 200, suffix: "mp3", coverArt: "cv", updatedAt: 1)
    }

    private func markDownloaded(_ store: NavidromeStore, _ id: String) throws {
        try store.upsert(download: DownloadRecord(
            id: id, status: .completed, localPath: "x", resumeOffset: 0,
            error: nil, createdAt: 1, updatedAt: 1))
    }

    private func count(_ store: NavidromeStore, _ table: String) throws -> Int {
        try store.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") ?? 0 }
    }

    // MARK: AC1/AC3 — saved when a download is requested

    func testDownloadSavesArtistAlbumAndTrack() throws {
        let store = try makeInMemoryNavidromeStore()
        let manager = DownloadManager(store: store)
        let api = NavidromeAPI(host: URL(string: "http://n.example.com")!, username: "a", password: "b")
        manager.download(track: track(), via: api)
        let saved = try store.writer.read { try Track.fetchOne($0, key: "t1") }
        XCTAssertEqual(saved?.title, "Song")
        XCTAssertEqual(saved?.artist, "Band")
        XCTAssertEqual(try store.writer.read { try Artist.fetchOne($0, key: "art-1") }?.name, "Band")
        XCTAssertNotNil(try store.writer.read { try Album.fetchOne($0, key: "alb-1") })
    }

    // MARK: AC8 — no artist / no album name

    func testTrackWithoutArtistGetsUnknownArtistRowAndKeepsNilTrackArtist() throws {
        let store = try makeInMemoryNavidromeStore()
        try store.cacheForDownload(track(artist: nil))
        XCTAssertEqual(try store.writer.read { try Artist.fetchOne($0, key: "art-1") }?.name, "Unknown Artist")
        XCTAssertEqual(try store.writer.read { try Album.fetchOne($0, key: "alb-1") }?.title, "Unknown Album")
        XCTAssertNil(try store.writer.read { try Track.fetchOne($0, key: "t1") }?.artist)
    }

    func testBlankArtistTreatedAsUnknown() throws {
        let store = try makeInMemoryNavidromeStore()
        try store.cacheForDownload(track(artist: "  "))
        XCTAssertEqual(try store.writer.read { try Artist.fetchOne($0, key: "art-1") }?.name, "Unknown Artist")
    }

    // MARK: AC6 — never overwrite fuller rows, never delete

    func testExistingArtistAndAlbumRowsAreNotOverwritten() throws {
        let store = try makeInMemoryNavidromeStore()
        try store.upsert(artists: [Artist(id: "art-1", name: "Real Band", sortName: "Band", albumCount: 4,
                                          coverArt: "ac", updatedAt: 5)])
        try store.upsert(albums: [Album(id: "alb-1", artistId: "art-1", title: "Real Album", year: 1999,
                                        trackCount: 10, updatedAt: 5)])
        try store.cacheForDownload(track(artist: nil))
        let artist = try XCTUnwrap(try store.writer.read { try Artist.fetchOne($0, key: "art-1") })
        XCTAssertEqual(artist.name, "Real Band")
        XCTAssertEqual(artist.albumCount, 4)
        XCTAssertEqual(artist.sortName, "Band")
        let album = try XCTUnwrap(try store.writer.read { try Album.fetchOne($0, key: "alb-1") })
        XCTAssertEqual(album.title, "Real Album")
        XCTAssertEqual(album.year, 1999)
        XCTAssertEqual(album.trackCount, 10)
    }

    func testSavingDoesNotDeleteOtherRows() throws {
        let store = try makeInMemoryNavidromeStore()
        try store.cacheForDownload(track("t1"))
        try store.cacheForDownload(track("t2", album: "alb-2", artistId: "art-2", artist: "Other"))
        try store.cacheForDownload(track("t1", title: "Renamed"))
        XCTAssertEqual(try count(store, "tracks"), 2)
        XCTAssertEqual(try count(store, "albums"), 2)
        XCTAssertEqual(try count(store, "artists"), 2)
    }

    func testResaveUpdatesTrackWithoutDuplicatesAndKeepsKnownArtistName() throws {
        let store = try makeInMemoryNavidromeStore()
        try store.cacheForDownload(track(title: "Old", artist: "Band"))
        try store.cacheForDownload(track(title: "New", artist: nil))
        XCTAssertEqual(try count(store, "tracks"), 1)
        let saved = try XCTUnwrap(try store.writer.read { try Track.fetchOne($0, key: "t1") })
        XCTAssertEqual(saved.title, "New")
        XCTAssertEqual(saved.artist, "Band", "a nil artist must not blank a known one")
    }

    func testSavingNeverTouchesDownloadRows() throws {
        let store = try makeInMemoryNavidromeStore()
        try markDownloaded(store, "t1")
        try store.cacheForDownload(track())
        XCTAssertEqual(try store.allDownloads().count, 1)
    }

    func testFailedSaveDoesNotStopDownload() throws {
        // A closed-over failure: drop the tracks table so the cache write throws.
        let store = try makeInMemoryNavidromeStore()
        try store.writer.write { try $0.execute(sql: "DROP TABLE tracks") }
        let manager = DownloadManager(store: store)
        let api = NavidromeAPI(host: URL(string: "http://n.example.com")!, username: "a", password: "b")
        manager.download(track: track(), via: api)
        XCTAssertNotNil(try store.download(forTrackID: "t1"), "download row must still be created")
    }

    // MARK: AC5 — older downloads get details when their album/playlist loads

    func testBackfillSavesOnlyAlreadyDownloadedTracks() throws {
        let store = try makeInMemoryNavidromeStore()
        try markDownloaded(store, "t1")
        try store.cacheDownloadDetails(for: [track("t1"), track("t2")], onlyDownloaded: true)
        XCTAssertNotNil(try store.writer.read { try Track.fetchOne($0, key: "t1") })
        XCTAssertNil(try store.writer.read { try Track.fetchOne($0, key: "t2") })
    }

    func testSecondBackfillWritesNothing() throws {
        let store = try makeInMemoryNavidromeStore()
        try markDownloaded(store, "t1")
        try store.cacheDownloadDetails(for: [track("t1")], onlyDownloaded: true)
        // Same details, newer updatedAt: a write would bump the stored updatedAt.
        var again = track("t1")
        again.updatedAt = 99
        try store.cacheDownloadDetails(for: [again], onlyDownloaded: true)
        XCTAssertEqual(try store.writer.read { try Track.fetchOne($0, key: "t1") }?.updatedAt, 1)
        // A real change is still saved.
        var renamed = track("t1", title: "Renamed")
        renamed.updatedAt = 100
        try store.cacheDownloadDetails(for: [renamed], onlyDownloaded: true)
        XCTAssertEqual(try store.writer.read { try Track.fetchOne($0, key: "t1") }?.title, "Renamed")
    }

    func testBackfillOneBadTrackDoesNotBlockOthers() throws {
        let store = try makeInMemoryNavidromeStore()
        try markDownloaded(store, "t1")
        try markDownloaded(store, "t2")
        // t1's album belongs to a different artist row that is a missing FK target
        // only if artist insert were skipped; force a failure with a trigger instead.
        try store.writer.write {
            try $0.execute(sql: """
                CREATE TRIGGER boom BEFORE INSERT ON tracks WHEN NEW.id = 't1'
                BEGIN SELECT RAISE(ABORT, 'boom'); END
                """)
        }
        try store.cacheDownloadDetails(for: [track("t1"), track("t2")], onlyDownloaded: true)
        XCTAssertNil(try store.writer.read { try Track.fetchOne($0, key: "t1") })
        XCTAssertNotNil(try store.writer.read { try Track.fetchOne($0, key: "t2") })
    }

    func testAlbumLoadBackfillsViaViewModel() async throws {
        let store = try makeInMemoryNavidromeStore()
        try markDownloaded(store, "s1")
        MockURLProtocolHandler.reset()
        let api = NavidromeAPI(host: URL(string: "http://n.example.com")!, username: "a", password: "b",
                               session: MockURLProtocolHandler.makeSession())
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","album":{"id":"al1","artistId":"ar1","name":"A",
        "songCount":1,"song":[{"id":"s1","albumId":"al1","artistId":"ar1","title":"Real Title","artist":"Real Artist"}]}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]
        let vm = NavidromeLibraryViewModel(api: api, store: store)
        await vm.loadTracks(for: Album(id: "al1", artistId: "ar1", title: "A", updatedAt: 0))
        let saved = try await store.writer.read { try Track.fetchOne($0, key: "s1") }
        XCTAssertEqual(saved?.title, "Real Title")
        XCTAssertEqual(saved?.artist, "Real Artist")
        MockURLProtocolHandler.reset()
    }

    // MARK: AC7 — Delete All Data

    func testDeleteLibraryCacheClearsMusicTablesOnly() throws {
        let store = try makeInMemoryNavidromeStore()
        try store.cacheForDownload(track())
        try markDownloaded(store, "t1")
        try store.upsert(audiobooks: [Audiobook(id: "b1", libraryItemId: "b1", libraryId: "l", title: "Book",
                                                 updatedAt: 1)])
        try DataDeletionService.deleteMusicDetails(in: store)
        XCTAssertEqual(try count(store, "tracks"), 0)
        XCTAssertEqual(try count(store, "albums"), 0)
        XCTAssertEqual(try count(store, "artists"), 0)
        XCTAssertEqual(try count(store, "downloads"), 1, "downloads are kept today and must stay")
        XCTAssertEqual(try count(store, "audiobooks"), 1)
    }

    // MARK: AC4 — no ID as a title

    func testMinimalTrackNeverShowsID() {
        let record = DownloadRecord(id: "abc123", status: .completed, localPath: nil, resumeOffset: 0,
                                    error: nil, createdAt: 0, updatedAt: 0)
        XCTAssertEqual(minimalTrack(from: record).title, "Unknown Track")
    }
}
