import XCTest
import GRDB
@testable import AdagioStream

// Two Audiobookshelf accounts can share an item id (the same server added
// twice, or two users on it). Each account has its own copy of a downloaded
// book or episode (beads_mobilemusic-r1kr, Android beads_adagio-aqd3): every
// lookup, request, delete and auto-delete goes to the asking account's row
// only. A row with no owner (saved before owners) belongs to no account: only
// the storage screen lists and deletes it (beads_mobilemusic-oi1h).
@MainActor
final class EpisodeDownloadOwnerTests: XCTestCase {

    private var store: NavidromeStore!
    private var manager: DownloadManager!
    private var made: [(id: String, owner: String?)] = []

    override func setUp() async throws {
        store = try makeInMemoryNavidromeStore()
        manager = DownloadManager(store: store)
    }

    override func tearDown() async throws {
        for (id, owner) in made {
            if let dir = DownloadManager.bookDirectoryURL(bookID: id, accountID: owner) { try? FileManager.default.removeItem(at: dir) }
        }
    }

    /// A one-file episode download of `owner` in `status`, with its file on disk when completed.
    @discardableResult
    private func saveEpisode(show: String = "show-1", episode: String, owner: String?, status: DownloadStatus = .completed) throws -> String {
        let id = AudiobookDownloadRecord.episodeRecordID(showID: show, episodeID: episode)
        var localPath: String?
        if status == .completed {
            let path = try XCTUnwrap(DownloadManager.bookFilePath(bookID: id, accountID: owner, ino: "ino"))
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: URL(fileURLWithPath: path))
            localPath = DownloadManager.storedPath(for: URL(fileURLWithPath: path))
        }
        made.append((id, owner))
        try store.upsert(audiobookDownload: AudiobookDownloadRecord(
            id: id, title: "Ep", status: status,
            files: [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 10, localPath: localPath)],
            chapters: [], createdAt: 0, updatedAt: 0, accountID: owner
        ))
        manager.refreshAudiobookDownloads()
        return id
    }

    private func isOnDevice(_ id: String, owner: String?) throws -> Bool {
        let row = try store.audiobookDownload(forBook: id, accountID: owner) != nil
        let path = try XCTUnwrap(DownloadManager.bookFilePath(bookID: id, accountID: owner, ino: "ino"))
        let file = FileManager.default.fileExists(atPath: path)
        XCTAssertEqual(row, file, "row and file go together")
        return row && file
    }

    private func api(_ account: String) throws -> AudiobookshelfAPI {
        let host = try XCTUnwrap(URL(string: "https://abs.example.test"))
        let auth = AudiobookshelfAuth(host: host, username: "listener", password: "pw", providerID: account,
                                      loadTokens: { _ in nil }, saveTokens: { _, _ in }, clearTokens: { _ in })
        return AudiobookshelfAPI(host: host, auth: auth)
    }

    private func requestEpisode(_ episode: String, as account: String) throws {
        let id = AudiobookDownloadRecord.episodeRecordID(showID: "show-1", episodeID: episode)
        made.append((id, account))
        manager.downloadBook(itemID: id, title: "Ep", author: nil, coverPath: nil, duration: 10,
                             files: [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 10)],
                             chapters: [], via: try api(account))
    }

    // MARK: Auto-delete (oi1h, kept)

    func testFinishingOnAKeepsBsDownload() throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-b")
        manager.deletePlayedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a")
        XCTAssertTrue(try isOnDevice(id, owner: "account-b"))
    }

    func testFinishingOwnDownloadDeletesIt() throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        manager.deletePlayedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a")
        XCTAssertFalse(try isOnDevice(id, owner: "account-a"))
    }

    func testRecordWithNoOwnerIsKept() throws {
        let id = try saveEpisode(episode: "ep-1", owner: nil)
        manager.deletePlayedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a")
        XCTAssertTrue(try isOnDevice(id, owner: nil))
    }

    /// The next episode plays on account B: the delete is for A's finished
    /// episode, and B's next episode stays.
    func testNextEpisodeOnAnotherAccountLeavesItAndDeletesTheFinishedOne() throws {
        let finished = try saveEpisode(episode: "ep-1", owner: "account-a")
        let next = try saveEpisode(episode: "ep-2", owner: "account-b")
        manager.deletePlayedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a")
        XCTAssertFalse(try isOnDevice(finished, owner: "account-a"))
        XCTAssertTrue(try isOnDevice(next, owner: "account-b"))
    }

    /// Both accounts have the episode: finishing it on A deletes only A's copy.
    func testFinishingOnADeletesOnlyAsCopyOfASharedEpisode() throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        try saveEpisode(episode: "ep-1", owner: "account-b")
        manager.deletePlayedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a")
        XCTAssertFalse(try isOnDevice(id, owner: "account-a"))
        XCTAssertTrue(try isOnDevice(id, owner: "account-b"))
    }

    // MARK: Row state and remove (r1kr)

    func testAnotherAccountsDownloadIsNotShownAsDownloaded() throws {
        try saveEpisode(episode: "ep-1", owner: "account-a")
        XCTAssertNotNil(manager.downloadedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a"))
        XCTAssertNil(manager.downloadedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-b"))
        let id = AudiobookDownloadRecord.episodeRecordID(showID: "show-1", episodeID: "ep-1")
        XCTAssertNotNil(manager.downloadRecord(id: id, accountID: "account-a"))
        XCTAssertNil(manager.downloadRecord(id: id, accountID: "account-b"), "the row shows no checkmark or Remove for B")
        XCTAssertNil(manager.downloadRecord(id: id, accountID: nil), "no ABS account: nothing is shown")
    }

    func testRecordWithNoOwnerIsNoAccountsDownload() throws {
        let id = try saveEpisode(episode: "ep-1", owner: nil)
        XCTAssertNil(manager.downloadedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a"))
        XCTAssertNil(manager.downloadRecord(id: id, accountID: "account-a"))
        XCTAssertNil(manager.downloadRecord(id: id, accountID: nil))
    }

    func testRemoveOnBLeavesAsDownload() throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        manager.deleteEpisodeDownload(showID: "show-1", episodeID: "ep-1", accountID: "account-b")
        XCTAssertTrue(try isOnDevice(id, owner: "account-a"))
        manager.deleteBookDownload(itemID: id, accountID: "account-b")
        XCTAssertTrue(try isOnDevice(id, owner: "account-a"))
        manager.deleteEpisodeDownload(showID: "show-1", episodeID: "ep-1", accountID: "account-a")
        XCTAssertFalse(try isOnDevice(id, owner: "account-a"))
    }

    func testRemoveOnAKeepsTheRecordWithNoOwner() throws {
        let id = try saveEpisode(episode: "ep-1", owner: nil)
        manager.deleteEpisodeDownload(showID: "show-1", episodeID: "ep-1", accountID: "account-a")
        XCTAssertTrue(try isOnDevice(id, owner: nil))
    }

    /// The storage screen lists every row and deletes the one it shows, owner unknown included.
    func testStorageScreenDeletesExactlyTheListedRow() throws {
        let id = try saveEpisode(episode: "ep-1", owner: nil)
        try saveEpisode(episode: "ep-1", owner: "account-a")
        let unowned = try XCTUnwrap(manager.audiobookDownloads.first { $0.accountID == nil })
        manager.deleteDownload(unowned)
        XCTAssertFalse(try isOnDevice(id, owner: nil))
        XCTAssertTrue(try isOnDevice(id, owner: "account-a"))
        XCTAssertEqual(Set(manager.audiobookDownloads.map(\.downloadKey)).count, manager.audiobookDownloads.count, "list keys are unique")
    }

    // MARK: Deleting an account (beads_mobilemusic-vlhf, Android beads_adagio-295)

    func testDeletingAnAccountDeletesOnlyItsDownloads() throws {
        let done = try saveEpisode(episode: "ep-1", owner: "account-a")
        let inFlight = try saveEpisode(episode: "ep-2", owner: "account-a", status: .downloading)
        let others = try saveEpisode(episode: "ep-1", owner: "account-b")   // same server's item, another account
        let ownerless = try saveEpisode(episode: "ep-1", owner: nil)
        manager.deleteAllForAccount("account-a")
        XCTAssertFalse(try isOnDevice(done, owner: "account-a"))
        XCTAssertNil(try store.audiobookDownload(forBook: inFlight, accountID: "account-a"))
        XCTAssertTrue(try isOnDevice(others, owner: "account-b"))
        XCTAssertTrue(try isOnDevice(ownerless, owner: nil))
        XCTAssertEqual(manager.audiobookDownloads.map(\.accountID).sorted { ($0 ?? "") < ($1 ?? "") }, [nil, "account-b"],
                       "the storage screen's list updates")
    }

    // MARK: Start / retry (r1kr)

    func testDownloadRecordsTheAccountItWasDownloadedWith() throws {
        try requestEpisode("ep-9", as: "account-a")
        let id = AudiobookDownloadRecord.episodeRecordID(showID: "show-1", episodeID: "ep-9")
        XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-a")?.accountID, "account-a")
    }

    /// B's download of an episode A failed, paused or queued makes B's own row; A's stays A's.
    func testDownloadOnBNeverTakesOverAsRow() throws {
        for (n, status) in [DownloadStatus.failed, .paused, .queued].enumerated() {
            let id = try saveEpisode(episode: "ep-\(n)", owner: "account-a", status: status)
            try requestEpisode("ep-\(n)", as: "account-b")
            XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-a")?.status, status, "\(status)")
            XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-a")?.accountID, "account-a")
            XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-b")?.status, .downloading)
        }
    }

    /// A's copy is complete: B's download is not a no-op, B gets its own copy in its own folder.
    func testDownloadOnBWhenAHasItCompleteMakesBsOwnCopy() throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        try requestEpisode("ep-1", as: "account-b")
        XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-b")?.status, .downloading)
        XCTAssertTrue(try isOnDevice(id, owner: "account-a"))
        XCTAssertNotEqual(DownloadManager.bookFilePath(bookID: id, accountID: "account-a", ino: "ino"),
                          DownloadManager.bookFilePath(bookID: id, accountID: "account-b", ino: "ino"))
    }

    func testDownloadOnAWithARecordWithNoOwnerMakesAsOwnRow() throws {
        let id = try saveEpisode(episode: "ep-1", owner: nil, status: .failed)
        try requestEpisode("ep-1", as: "account-a")
        XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: nil)?.status, .failed, "owner unknown stays as it was")
        XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-a")?.status, .downloading)
    }

    /// A file landing for B's copy never writes to A's row.
    func testFinishedFileMarksOnlyItsAccountsRow() throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a", status: .downloading)
        try saveEpisode(episode: "ep-1", owner: "account-b", status: .downloading)
        manager.markBookFileComplete(bookID: id, accountID: "account-b", ino: "ino", localPath: "abs-accounts/b/x.audio")
        XCTAssertNil(try store.audiobookDownload(forBook: id, accountID: "account-a")?.files.first?.localPath)
        XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-b")?.files.first?.localPath, "abs-accounts/b/x.audio")
    }

    // MARK: Resume cache (r1kr)

    func testSavedPlaceGoesToThePlayingAccountsCopyOnly() async throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        try saveEpisode(episode: "ep-1", owner: nil)
        await manager.updateDownloadedCurrentTime(itemID: id, via: .queueTest(account: "account-b"), currentTime: 7).value
        XCTAssertNil(try store.audiobookDownload(forBook: id, accountID: "account-a")?.currentTime)
        XCTAssertNil(try store.audiobookDownload(forBook: id, accountID: nil)?.currentTime)
        await manager.updateDownloadedCurrentTime(itemID: id, via: .queueTest(account: "account-a"), currentTime: 9).value
        XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-a")?.currentTime, 9)
    }

    // MARK: Whose place (beads_mobilemusic-fj7w)

    /// An account edited from ann to bob on the same server keeps its ID.
    private let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "account-a")
    private let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob", account: "account-a")

    private func place(_ id: String, for api: AudiobookshelfAPI) async throws -> TimeInterval? {
        try XCTUnwrap(store.audiobookDownload(forBook: id, accountID: "account-a")).place(by: await api.auth.users())
    }

    /// As builds before 319 saved it: with no user.
    private func savePlaceBefore319(_ id: String, at time: Double) throws {
        try store.writer.write { db in
            try db.execute(sql: "UPDATE audiobook_downloads SET currentTime = ? WHERE id = ? AND accountID = 'account-a'", arguments: [time, id])
        }
    }

    func testAPlaceSavedByOneUserIsNoPlaceForAnotherOnTheSameAccount() async throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        await manager.updateDownloadedCurrentTime(itemID: id, via: ann, currentTime: 456).value
        let annsPlace = try await place(id, for: ann)
        let bobsPlace = try await place(id, for: bob)
        XCTAssertEqual(annsPlace, 456)
        XCTAssertNil(bobsPlace, "bob never resumes at, or sends, ann's place")
    }

    func testAnAddressEditBySameUserKeepsThePlace() async throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        await manager.updateDownloadedCurrentTime(itemID: id, via: ann, currentTime: 456).value
        let moved = AudiobookshelfAPI.queueTest(host: "https://abs.other:8443", name: "ann", userID: "user-ann", account: "account-a")
        try await manager.keepPlaces(of: ann.placeOwner(), editedTo: moved.auth.users())
        let kept = try await place(id, for: moved)
        XCTAssertEqual(kept, 456)
    }

    /// A place saved before build 319 has no user: its account's user at the edit, who keeps it.
    func testAnEditToAnotherUserGivesAnOlderPlaceToTheUserBefore() async throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        try savePlaceBefore319(id, at: 12)
        let before = try await place(id, for: bob)
        XCTAssertEqual(before, 12, "no user: the account's current user's")
        try await manager.keepPlaces(of: ann.placeOwner(), editedTo: bob.auth.users())
        let bobsPlace = try await place(id, for: bob)
        let annsPlace = try await place(id, for: ann)
        XCTAssertNil(bobsPlace)
        XCTAssertEqual(annsPlace, 12, "ann's again if the account is edited back")
        XCTAssertNotNil(try manager.downloadedEpisode(showID: "show-1", episodeID: "ep-1", accountID: "account-a"), "the download stays")
    }

    func testAnEditFromAnUnknownUserLeavesTheOlderPlaceToNobody() async throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        try savePlaceBefore319(id, at: 12)
        let unknown = ABSPlaceOwner(account: "account-a", server: "abs.example", users: [])
        try await manager.keepPlaces(of: unknown, editedTo: bob.auth.users())
        let bobsPlace = try await place(id, for: bob)
        XCTAssertNil(bobsPlace)
    }

    /// Ann's session may still be playing after the edit: what it saves stays ann's.
    func testAnnsSessionSavingAfterTheEditIsNoPlaceForBob() async throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        try await manager.keepPlaces(of: ann.placeOwner(), editedTo: bob.auth.users())
        await manager.updateDownloadedCurrentTime(itemID: id, via: ann, currentTime: 99).value
        let bobsPlace = try await place(id, for: bob)
        XCTAssertNil(bobsPlace)
        await manager.updateDownloadedCurrentTime(itemID: id, via: bob, currentTime: 5).value
        let bobsOwn = try await place(id, for: bob)
        XCTAssertEqual(bobsOwn, 5)
    }

    /// beads_mobilemusic-zytt (Android's `placeUserOf`): a place saved with no known user is ''. Nil
    /// would be the account's current user's, so bob would resume at it.
    func testAPlaceSavedWithNoKnownUserIsNoKnownUsersPlace() async throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        let nobody = AudiobookshelfAPI.queueTest(name: "", account: "account-a")
        let users = await nobody.auth.users()
        XCTAssertEqual(users, [], "no user ID in the token, no name")
        await manager.updateDownloadedCurrentTime(itemID: id, via: nobody, currentTime: 30).value
        XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-a")?.placeUser, "")
        let bobsPlace = try await place(id, for: bob)
        let annsPlace = try await place(id, for: ann)
        XCTAssertNil(bobsPlace)
        XCTAssertNil(annsPlace)
    }

    /// Only the edited account's places with no user are kept, and again changes nothing.
    func testKeepingPlacesTouchesOnlyThatAccountsPlacesWithNoUser() async throws {
        let id = try saveEpisode(episode: "ep-1", owner: "account-a")
        let other = try saveEpisode(episode: "ep-1", owner: "account-b")
        let saved = try saveEpisode(episode: "ep-2", owner: "account-a")
        try savePlaceBefore319(id, at: 12)
        await manager.updateDownloadedCurrentTime(itemID: saved, via: bob, currentTime: 5).value
        try await manager.keepPlaces(of: ann.placeOwner(), editedTo: bob.auth.users())
        let annsHash = AudiobookDownloadRecord.placeUser(for: await ann.auth.users())
        let bobsHash = AudiobookDownloadRecord.placeUser(for: await bob.auth.users())
        XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-a")?.placeUser, annsHash)
        XCTAssertEqual(try store.audiobookDownload(forBook: saved, accountID: "account-a")?.placeUser, bobsHash, "a place with a user stays its")
        XCTAssertNil(try store.audiobookDownload(forBook: other, accountID: "account-b")?.placeUser, "another account's stays")

        try await manager.keepPlaces(of: bob.placeOwner(), editedTo: ann.auth.users())
        XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-a")?.placeUser, annsHash, "again: unchanged")
        XCTAssertEqual(try store.audiobookDownload(forBook: id, accountID: "account-a")?.currentTime, 12)
    }

    /// A place saved before build 319 is kept, with no user: its account's current user's.
    func testMigrationKeepsPlacesWithNoUser() async throws {
        let queue = try DatabaseQueue()
        try NavidromeStore.migrator.migrate(queue, upTo: "keyAudiobookDownloadsByAccount")
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO audiobook_downloads
                    (id, accountID, title, status, filesJSON, chaptersJSON, createdAt, updatedAt, currentTime)
                VALUES ('book-1', 'account-a', 'Book', 'completed', '[]', '[]', 1, 2, 42)
                """)
        }
        try NavidromeStore.migrator.migrate(queue)
        let row = try XCTUnwrap(NavidromeStore(writer: queue).audiobookDownload(forBook: "book-1", accountID: "account-a"))
        XCTAssertEqual(row.currentTime, 42)
        XCTAssertNil(row.placeUser)
        let users = await ann.auth.users()
        XCTAssertEqual(row.place(by: users), 42)
    }

    // MARK: A new download keeps the user's server place (beads_mobilemusic-w3qj)

    private func download(_ id: String, as api: AudiobookshelfAPI, sessionAt time: Double) async {
        made.append((id, "account-a"))
        manager.downloadBook(itemID: id, title: "Book", author: nil, coverPath: nil, duration: 36_000,
                             files: [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 36_000)],
                             chapters: [], place: (time, await api.auth.users()), via: api)
    }

    private func offlineResume(_ id: String, as api: AudiobookshelfAPI) async throws -> Double {
        let row = try XCTUnwrap(store.audiobookDownload(forBook: id, accountID: "account-a"))
        return AudioPlayerService.downloadedBookResume(override: nil, pending: nil, download: row, users: await api.auth.users(), total: 36_000)
    }

    func testADownloadFromASessionAt5hResumesOfflineAt5h() async throws {
        await download("li_5h", as: ann, sessionAt: 18_000)
        let resume = try await offlineResume("li_5h", as: ann)
        XCTAssertEqual(resume, 18_000, accuracy: 0.001)
        let bobsResume = try await offlineResume("li_5h", as: bob)
        XCTAssertEqual(bobsResume, 0, accuracy: 0.001, "still never another user's place")
    }

    func testADownloadKeepsALaterOwnPlace() async throws {
        let id = "li_later"
        made.append((id, "account-a"))
        var failed = AudiobookDownloadRecord(id: id, title: "Book", status: .failed, files: [], chapters: [],
                                             createdAt: 0, updatedAt: 0, currentTime: 20_000, accountID: "account-a")
        failed.placeUser = AudiobookDownloadRecord.placeUser(for: await ann.auth.users())
        try store.upsert(audiobookDownload: failed)
        await download(id, as: ann, sessionAt: 18_000)
        let resume = try await offlineResume(id, as: ann)
        XCTAssertEqual(resume, 20_000, accuracy: 0.001)
    }

    // MARK: A new episode download keeps the user's server place (beads_mobilemusic-v0u5)

    private let show = PodcastShow(id: "show-1", libraryId: "lib", title: "Show", author: nil)

    private func episode(_ id: String) throws -> ABSEpisodeDTO {
        let file = try JSONDecoder().decode(ABSAudioFileDTO.self, from: Data(#"{"index":0,"ino":"ino","duration":3600}"#.utf8))
        return ABSEpisodeDTO(id: id, title: "Ep", duration: 3600, audioFile: file)
    }

    /// Serves `answer` for `path`, `{}` for anything else.
    private func serve(_ path: String, _ answer: MockURLProtocolHandler.Response) {
        MockURLProtocolHandler.reset()
        addTeardownBlock { MockURLProtocolHandler.reset() }
        MockURLProtocolHandler.responder = { $0.url?.path == path ? answer : .init(json: "{}") }
    }

    private func downloaded(_ episodeID: String) throws -> AudiobookDownloadRecord {
        let id = AudiobookDownloadRecord.episodeRecordID(showID: "show-1", episodeID: episodeID)
        made.append((id, "account-a"))
        return try XCTUnwrap(store.audiobookDownload(forBook: id, accountID: "account-a"))
    }

    /// An episode downloaded while the server has ann's place at 30 min, opened offline with no
    /// server data (the Downloads list, CarPlay, the last item: no list place, no progress on
    /// the episode) starts there, not at 0, so no place queued from 0 moves the server back.
    func testAnEpisodeDownloadedAt30MinResumesOfflineThere() async throws {
        serve("/api/me/progress/show-1/ep-30", .init(json: #"{"currentTime":1800,"lastUpdate":1000,"isFinished":false}"#))
        await AudiobookshelfLibraryViewModel.downloadEpisode(try episode("ep-30"), show: show, using: manager, via: ann)
        let row = try downloaded("ep-30")
        let resume = AudioPlayerService.downloadedBookResume(override: nil, pending: nil, download: row, users: await ann.auth.users(), total: 3600)
        XCTAssertEqual(resume, 1800, accuracy: 0.001)
        let bobsResume = AudioPlayerService.downloadedBookResume(override: nil, pending: nil, download: row, users: await bob.auth.users(), total: 3600)
        XCTAssertEqual(bobsResume, 0, accuracy: 0.001, "never another user's place")
    }

    func testAnEpisodeWithNoServerPlaceStillDownloadsWithNoPlace() async throws {
        serve("/api/me/progress/show-1/ep-new", .init(json: "Not Found", statusCode: 404))
        await AudiobookshelfLibraryViewModel.downloadEpisode(try episode("ep-new"), show: show, using: manager, via: ann)
        let row = try downloaded("ep-new")
        XCTAssertEqual(row.status, .downloading)
        XCTAssertNil(row.currentTime)
    }

    func testAFinishedEpisodeSavesPlace0() async throws {
        serve("/api/me/progress/show-1/ep-done", .init(json: #"{"currentTime":2000,"lastUpdate":1000,"isFinished":true}"#))
        await AudiobookshelfLibraryViewModel.downloadEpisode(try episode("ep-done"), show: show, using: manager, via: ann)
        XCTAssertEqual(try downloaded("ep-done").currentTime, 0)
    }

    func testDownloadAllReadsEveryPlaceOnce() async throws {
        serve("/api/me", .init(json: #"{"mediaProgress":[{"libraryItemId":"show-1","episodeId":"ep-a","currentTime":600,"lastUpdate":1},{"libraryItemId":"show-1","episodeId":"ep-b","currentTime":3000,"lastUpdate":1,"isFinished":true}]}"#))
        await AudiobookshelfLibraryViewModel.downloadEpisodes(try ["ep-a", "ep-b", "ep-c"].map(episode), show: show, using: manager, via: ann)
        XCTAssertEqual(try downloaded("ep-a").currentTime, 600)
        XCTAssertEqual(try downloaded("ep-b").currentTime, 0, "finished")
        XCTAssertNil(try downloaded("ep-c").currentTime, "no place on the server")
        let reads = MockURLProtocolHandler.capturedRequests.compactMap(\.url?.path).filter { $0.hasPrefix("/api/me") }
        XCTAssertEqual(reads, ["/api/me"])
    }

    func testDownloadAllStartsWithNoPlaceWhenTheReadFails() async throws {
        serve("/api/me", .init(json: "boom", statusCode: 500))
        await AudiobookshelfLibraryViewModel.downloadEpisodes(try ["ep-x"].map(episode), show: show, using: manager, via: ann)
        let row = try downloaded("ep-x")
        XCTAssertEqual(row.status, .downloading)
        XCTAssertNil(row.currentTime)
    }

    // MARK: Task descriptions (r1kr)

    func testTaskDescriptionCarriesTheAccount() {
        let id = AudiobookDownloadRecord.episodeRecordID(showID: "show-1", episodeID: "ep-1")
        let parsed = DownloadManager.parseBookTaskDescription(DownloadManager.bookTaskDescription(bookID: id, accountID: "account-a", ino: "1"))
        XCTAssertEqual(parsed?.bookID, id)
        XCTAssertEqual(parsed?.ino, "1")
        XCTAssertEqual(parsed?.accountID, "account-a")
        let legacy = DownloadManager.parseBookTaskDescription("abs#li_abc#649644248522215260")
        XCTAssertEqual(legacy?.bookID, "li_abc")
        XCTAssertEqual(legacy?.ino, "649644248522215260")
        XCTAssertNil(legacy?.accountID, "a task from an older build names no account")
    }

    /// A task from an older build belongs to the only row with its id, or to none.
    func testOlderTaskBelongsToTheOnlyRowWithItsID() throws {
        let id = try saveEpisode(episode: "ep-1", owner: nil, status: .downloading)
        XCTAssertEqual(DownloadManager.taskRecord(bookID: id, accountID: nil, store: store)?.downloadKey,
                       try store.audiobookDownload(forBook: id, accountID: nil)?.downloadKey)
        try saveEpisode(episode: "ep-1", owner: "account-b", status: .downloading)
        XCTAssertNil(DownloadManager.taskRecord(bookID: id, accountID: nil, store: store), "two rows: it can't be placed")
        XCTAssertEqual(DownloadManager.taskRecord(bookID: id, accountID: "account-b", store: store)?.accountID, "account-b")
    }

    // MARK: Migration (r1kr)

    /// Rows saved before r1kr keep their owner (or no owner), files and every field;
    /// afterwards a second account can have its own row of the same id.
    func testMigrationKeepsOwnersAndFiles() async throws {
        let queue = try DatabaseQueue()
        try NavidromeStore.migrator.migrate(queue, upTo: "addAudiobookDownloadAccountID")
        let owned = AudiobookDownloadRecord.episodeRecordID(showID: "show-1", episodeID: "ep-1")
        let filesJSON = #"[{"index":0,"ino":"a","startOffset":0,"duration":100,"localPath":"abs/x/a.audio"}]"#
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO audiobook_downloads
                    (id, title, author, coverPath, duration, status, filesJSON, chaptersJSON, error, createdAt, updatedAt, currentTime, accountID)
                VALUES (?, 'Episode One', 'Show A', '/api/items/show-1/cover', 100, 'completed', ?, '[]', NULL, 1000, 2000, 42, 'account-a'),
                       ('book-1', 'Book', NULL, NULL, NULL, 'failed', '[]', '[]', 'boom', 1, 2, NULL, NULL)
                """, arguments: [owned, filesJSON])
        }

        try NavidromeStore.migrator.migrate(queue)
        let migrated = try NavidromeStore(writer: queue)

        XCTAssertEqual(try migrated.allAudiobookDownloads().count, 2)
        let row = try XCTUnwrap(migrated.audiobookDownload(forBook: owned, accountID: "account-a"))
        XCTAssertEqual(row.accountID, "account-a")
        XCTAssertEqual(row.title, "Episode One")
        XCTAssertEqual(row.author, "Show A")
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(row.files.first?.localPath, "abs/x/a.audio", "the stored file path is kept")
        XCTAssertEqual(row.currentTime, 42)
        XCTAssertEqual(row.createdAt, 1000)
        XCTAssertEqual(row.updatedAt, 2000)

        let old = try XCTUnwrap(migrated.audiobookDownload(forBook: "book-1", accountID: nil))
        XCTAssertNil(old.accountID, "nothing stored ties an old row to one account")
        XCTAssertEqual(old.error, "boom")
        XCTAssertNil(try migrated.audiobookDownload(forBook: "book-1", accountID: "account-a"))

        try migrated.upsert(audiobookDownload: AudiobookDownloadRecord(id: owned, title: "B", status: .queued, files: [], chapters: [],
                                                                       createdAt: 3, updatedAt: 3, accountID: "account-b"))
        XCTAssertEqual(try migrated.audiobookDownload(forBook: owned, accountID: "account-a")?.title, "Episode One")
        XCTAssertEqual(try migrated.audiobookDownload(forBook: owned, accountID: "account-b")?.title, "B")
    }

    // MARK: File names (r1kr)

    func testFilesOfEachAccountLiveApartAndOldOnesKeepTheirPlace() {
        let a = DownloadManager.bookFilePath(bookID: "li_ok", accountID: "account-a", ino: "1")
        XCTAssertNotNil(a)
        XCTAssertNotEqual(a, DownloadManager.bookFilePath(bookID: "li_ok", accountID: "account-b", ino: "1"))
        XCTAssertTrue(a?.contains("account-a") == true)
        XCTAssertEqual(DownloadManager.bookFilePath(bookID: "li_ok", accountID: nil, ino: "1"),
                       DownloadManager.downloadsDirectory().appendingPathComponent("abs/li_ok/1.audio").path,
                       "no owner: the folder older builds used")
        XCTAssertNil(DownloadManager.bookDirectoryURL(bookID: "li_ok", accountID: ""))
    }
}
