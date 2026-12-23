import XCTest
import GRDB
@testable import AdagioStream

// beads_mobilemusic-oi1h: two Audiobookshelf accounts can share an episode id
// (the same server added twice, or two users on it), and the row is the one
// copy on the device. Auto-delete after played removes only the finishing
// account's copy; a row with no owner (saved before owners) is kept.
@MainActor
final class EpisodeDownloadOwnerTests: XCTestCase {

    private var store: NavidromeStore!
    private var manager: DownloadManager!
    private var made: [String] = []

    override func setUp() async throws {
        store = try makeInMemoryNavidromeStore()
        manager = DownloadManager(store: store)
    }

    override func tearDown() async throws {
        for id in made { if let dir = DownloadManager.bookDirectoryURL(bookID: id) { try? FileManager.default.removeItem(at: dir) } }
    }

    /// A completed one-file episode download owned by `owner`, with its file on disk.
    private func saveEpisode(show: String = "show-1", episode: String, owner: String?) throws -> String {
        let id = AudiobookDownloadRecord.episodeRecordID(showID: show, episodeID: episode)
        let dir = try XCTUnwrap(DownloadManager.bookDirectoryURL(bookID: id))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("ino.audio")
        try Data("audio".utf8).write(to: file)
        made.append(id)
        try store.upsert(audiobookDownload: AudiobookDownloadRecord(
            id: id, title: "Ep", status: .completed,
            files: [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 10, localPath: file.path)],
            chapters: [], createdAt: 0, updatedAt: 0, accountID: owner
        ))
        return id
    }

    private func isOnDevice(_ id: String) throws -> Bool {
        let row = try store.audiobookDownload(forBook: id) != nil
        let dir = try XCTUnwrap(DownloadManager.bookDirectoryURL(bookID: id))
        let file = FileManager.default.fileExists(atPath: dir.appendingPathComponent("ino.audio").path)
        XCTAssertEqual(row, file, "row and file go together")
        return row && file
    }

    func testFinishingOnAKeepsBsDownload() throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-b")
        manager.deletePlayedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a")
        XCTAssertTrue(try isOnDevice(id))
    }

    func testFinishingOwnDownloadDeletesIt() throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        manager.deletePlayedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a")
        XCTAssertFalse(try isOnDevice(id))
    }

    func testRecordWithNoOwnerIsKept() throws {
        let id = try saveEpisode(episode: "ep-1", owner: nil)
        manager.deletePlayedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a")
        XCTAssertTrue(try isOnDevice(id))
    }

    /// The next episode plays on account B: the delete is for A's finished
    /// episode, and B's next episode stays.
    func testNextEpisodeOnAnotherAccountLeavesItAndDeletesTheFinishedOne() throws {
        let finished = try saveEpisode(episode: "ep-1", owner: "account-a")
        let next = try saveEpisode(episode: "ep-2", owner: "account-b")
        manager.deletePlayedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a")
        XCTAssertFalse(try isOnDevice(finished))
        XCTAssertTrue(try isOnDevice(next))
    }

    /// The owner is checked again in the same write that deletes the row.
    func testStoreDeletesOnlyForTheOwner() throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-b")
        XCTAssertNil(try store.deleteAudiobookDownload(forBook: id, ownedBy: "account-a"))
        XCTAssertNotNil(try store.audiobookDownload(forBook: id))
        XCTAssertEqual(try store.deleteAudiobookDownload(forBook: id, ownedBy: "account-b")?.id, id)
        XCTAssertNil(try store.audiobookDownload(forBook: id))
    }

    func testDownloadRecordsTheAccountItWasDownloadedWith() throws {
        let host = try XCTUnwrap(URL(string: "https://abs.example.test"))
        let auth = AudiobookshelfAuth(host: host, username: "listener", password: "pw",
                                      providerID: "account-a",
                                      loadTokens: { _ in nil }, saveTokens: { _, _ in }, clearTokens: { _ in })
        let api = AudiobookshelfAPI(host: host, auth: auth)
        let id = AudiobookDownloadRecord.episodeRecordID(showID: "show-1", episodeID: "ep-9")
        made.append(id)
        manager.downloadBook(itemID: id, title: "Ep", author: nil, coverPath: nil, duration: 10,
                             files: [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 10)],
                             chapters: [], via: api)
        XCTAssertEqual(try store.audiobookDownload(forBook: id)?.accountID, "account-a")
    }

    /// Rows saved before owners existed: the migration adds the column without
    /// touching them, they decode with no owner, and nothing else changes.
    func testOldRecordDecodesAndMigratesWithNoOwner() async throws {
        let queue = try DatabaseQueue()
        try NavidromeStore.migrator.migrate(queue, upTo: "addAudiobookDownloadCurrentTime")
        let id = AudiobookDownloadRecord.episodeRecordID(showID: "show-1", episodeID: "ep-1")
        let filesJSON = #"[{"index":0,"ino":"a","startOffset":0,"duration":100,"localPath":"abs/x/a.audio"}]"#
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO audiobook_downloads
                    (id, title, author, coverPath, duration, status, filesJSON, chaptersJSON, error, createdAt, updatedAt, currentTime)
                VALUES (?, 'Episode One', 'Show A', '/api/items/show-1/cover', 100, 'completed', ?, '[]', NULL, 1000, 2000, 42)
                """, arguments: [id, filesJSON])
        }

        try NavidromeStore.migrator.migrate(queue)
        let migrated = try NavidromeStore(writer: queue)

        let row = try XCTUnwrap(migrated.audiobookDownload(forBook: id))
        XCTAssertNil(row.accountID, "nothing stored ties an old row to one account")
        XCTAssertEqual(row.title, "Episode One")
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(row.files.first?.localPath, "abs/x/a.audio")
        XCTAssertEqual(row.currentTime, 42)
        XCTAssertEqual(row.updatedAt, 2000)
        XCTAssertNil(try migrated.deleteAudiobookDownload(forBook: id, ownedBy: "account-a"), "an old row is kept")
    }
}
