import XCTest
@testable import AdagioStream

/// beads_mobilemusic-zzfn: Delete All My Data leaves nothing behind.
@MainActor
final class DataDeletionServiceTests: XCTestCase {
    private let persistence = PersistenceService.shared
    private let player = AudioPlayerService.shared

    override func tearDown() async throws {
        player.stop()
        await ABSProgressSyncQueue.shared.deleteAll()
        await persistence.delete(Constants.StorageKeys.favorites)
        await persistence.deleteSetAsideFiles()
    }

    /// A file without read permission stands in for a full disk: no copy can be made of it.
    func testADamagedFileIsRemovedWhenItCannotBeCopied() async throws {
        let file = Constants.StorageKeys.favorites
        let url = await persistence.baseDirectoryURL().appendingPathComponent(file)
        try Data("not json".utf8).write(to: url)
        let read: [String]? = try await persistence.stored(in: file)
        XCTAssertNil(read)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        await deleteAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAnOpenAudiobookDoesNotRefillTheProgressQueue() async throws {
        let host = URL(string: "https://abs.example")!
        let auth = AudiobookshelfAuth(
            host: host, username: "u", password: "p", providerID: "delete-all",
            loadTokens: { _ in nil }, saveTokens: { _, _ in }, clearTokens: { _ in }
        )
        let file = AudiobookTimeline.File(index: 0, startOffset: 0, duration: 100, contentPath: "/b")
        player.audiobookSession = AudiobookSession(
            book: Audiobook(id: "b", libraryItemId: "b", libraryId: "l", title: "Book", updatedAt: 0), sessionID: "s",
            timeline: AudiobookTimeline(files: [file]), api: AudiobookshelfAPI(host: host, auth: auth),
            startFile: file, startGlobalTime: 0, isOffline: true
        )
        player.syncAudiobookProgress(force: true)
        await deleteAll()
        XCTAssertNil(player.audiobookSession)
        let isEmpty = await ABSProgressSyncQueue.shared.isEmpty
        XCTAssertTrue(isEmpty)
    }

    /// beads_mobilemusic-pzaz (Android awjr): every download goes, music, books and episodes, in flight too,
    /// the copy kept apart for no account, covers, a partial file no row names and resume data.
    func testDownloadsAndWhatIsLeftOfThemAreDeleted() async throws {
        let store = NavidromeStore.shared
        let downloads = DownloadManager.downloadsDirectory()
        let track = try XCTUnwrap(DownloadManager.trackFileURL(trackID: "pzaz-track", suffix: "mp3"))
        try Data("audio".utf8).write(to: track)
        try store.upsert(download: DownloadRecord(id: "pzaz-track", status: .completed, localPath: DownloadManager.storedPath(for: track),
                                                  resumeOffset: 5, createdAt: 1, updatedAt: 1))
        for owner in ["pzaz-account", nil] as [String?] {
            let path = URL(fileURLWithPath: try XCTUnwrap(DownloadManager.bookFilePath(bookID: "pzaz-book", accountID: owner, ino: "ino")))
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("half".utf8).write(to: path)  // landed, not yet in the row
            try Data("jpg".utf8).write(to: path.deletingLastPathComponent().appendingPathComponent("cover"))
            try store.upsert(audiobookDownload: AudiobookDownloadRecord(
                id: "pzaz-book", title: "Book", status: .downloading,
                files: [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 10, localPath: nil)],
                chapters: [], createdAt: 1, updatedAt: 1, currentTime: nil, accountID: owner
            ))
        }
        try Data("partial".utf8).write(to: downloads.appendingPathComponent("no-row.mp3"))
        DownloadManager.persistResumeData(Data("resume".utf8), forTrackID: "pzaz-track")

        await deleteAll()

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: downloads.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: DownloadManager.resumeDataDirectory().path), [])
        XCTAssertNil(try store.download(forTrackID: "pzaz-track"))
        XCTAssertEqual(try store.allAudiobookDownloads().count, 0)
        XCTAssertTrue(DownloadManager.shared.downloads.isEmpty && DownloadManager.shared.audiobookDownloads.isEmpty)
    }

    private func deleteAll() async {
        let providers = ProviderManager(
            automaticallyLoad: false,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: .inMemory()
        )
        let settings = SettingsViewModel(
            audioPlayer: player, providerManager: providers,
            settingsFilename: Constants.StorageKeys.settings, automaticallyLoad: false
        )
        await DataDeletionService.deleteAllData(settingsViewModel: settings, providerManager: providers)
    }
}

/// beads_mobilemusic-pzaz (Android awjr): Delete All first sends the queued book places, waiting at most 5 seconds.
final class DeleteAllSendsQueuedPlacesTests: XCTestCase {
    private var file: URL!
    private let sent = NSLockedBox<[String]>([])
    private let holdAnswers = NSLockedBox(false)
    private let answer = DispatchSemaphore(value: 0)
    /// The server's progress for the item: none.
    private let progress = NSLockedBox(MockURLProtocolHandler.Response(json: "{}", statusCode: 404))
    private let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("pzaz-\(UUID().uuidString).json")
        ABSPlaceSalt.useFixedForTests()
        MockURLProtocolHandler.reset()
        MockURLProtocolHandler.responder = { [sent, holdAnswers, answer, progress] request in
            if holdAnswers.value, request.httpMethod == "PATCH" { answer.wait() }  // the send, not the checks before it
            let path = request.url?.path ?? ""
            sent.update { $0.append("\(request.httpMethod ?? "") \(path)") }
            if path.hasPrefix("/api/items/") { return .init(json: #"{"id":"\#(request.url!.lastPathComponent)"}"#) }
            if path.hasPrefix("/api/me/progress/"), request.httpMethod == "GET" { return progress.value }
            return .init(json: "{}")
        }
    }

    override func tearDown() {
        holdAnswers.update { $0 = false }
        answer.signal()
        MockURLProtocolHandler.reset()
        try? FileManager.default.removeItem(at: file)
        ABSPlaceSalt.restoreForTests()
    }

    private func queue(accounts: @escaping @Sendable () async -> [ABSAccount]) async -> ABSProgressSyncQueue {
        let queue = ABSProgressSyncQueue(fileURL: file, accounts: accounts)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "b", currentTime: 30, duration: 100, lastUpdate: now), via: ann)
        return queue
    }

    private var annAccount: ABSAccount { ABSAccount(id: ann.auth.providerID, host: ann.host) }

    func testQueuedPlacesAreSentFirst() async {
        let account = annAccount
        let queue = await queue { [account] }

        await DataDeletionService.sendQueuedPlaces(via: [ann], queue: queue)

        XCTAssertEqual(sent.value, ["GET /api/items/b", "GET /api/me/progress/b", "PATCH /api/me/progress/batch/update"])
        let left = await queue.isEmpty
        XCTAssertTrue(left)
    }

    /// A place left from an earlier run is sent first only when the server has nothing newer, as on Android:
    /// Delete All sends through the same flush (beads_mobilemusic-7vac).
    func testAPlaceFromAnEarlierRunIsCheckedFirst() async {
        let account = annAccount
        _ = await queue { [account] }
        let nextRun = ABSProgressSyncQueue(fileURL: file, accounts: { [account] })
        progress.update { $0 = .init(json: #"{"lastUpdate":\#(Int64.max)}"#) }

        await DataDeletionService.sendQueuedPlaces(via: [ann], queue: nextRun)

        XCTAssertEqual(sent.value, ["GET /api/items/b", "GET /api/me/progress/b"], "the server's is newer: not sent")
        let left = await nextRun.isEmpty
        XCTAssertTrue(left)
    }

    /// No answer: Delete All goes on after the limit, Android's 5 seconds.
    func testASendThatHangsIsWaitedForAtMostTheLimit() async {
        XCTAssertEqual(DataDeletionService.sendBeforeDeleteLimit, .seconds(5))
        let account = annAccount
        let queue = await queue { [account] }
        holdAnswers.update { $0 = true }
        let start = Date()

        await DataDeletionService.sendQueuedPlaces(via: [ann], queue: queue, limit: .milliseconds(300))

        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    /// A send still going at the Delete All stops: hashing a place again would store a new salt after it.
    func testASendCaughtByDeleteAllMakesNoNewSalt() async {
        let account = annAccount
        let blocking = NSLockedBox(false)
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let queue = await queue {
            if blocking.value {
                enter.yield()
                for await _ in released { break }
            }
            return [account]
        }
        blocking.update { $0 = true }
        let flushing = Task { await queue.flush(via: ann) }
        for await _ in entered { break }

        await queue.deleteAll()
        let loads = NSLockedBox(0)
        ABSPlaceSalt.load = { loads.update { $0 += 1 }; return Data(repeating: 7, count: 32) }
        release.yield()
        _ = await flushing.value

        XCTAssertEqual(loads.value, 0)
        XCTAssertEqual(sent.value, [])
    }

    /// A flush waiting behind a slow one starts only after the Delete All: it must stop too (PR #101 review, P1).
    func testAFlushWaitingBehindAnotherAtDeleteAllMakesNoNewSalt() async {
        let bob = AudiobookshelfAPI.queueTest(host: "https://other.example", name: "bob", userID: "user-bob")
        let accounts = [annAccount, ABSAccount(id: bob.auth.providerID, host: bob.host)]
        let blocking = NSLockedBox(false)
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let queue = await queue {
            if blocking.value {
                blocking.update { $0 = false }  // the first send only
                enter.yield()
                for await _ in released { break }
            }
            return accounts
        }
        blocking.update { $0 = true }
        let first = Task { await queue.flush(via: ann) }
        for await _ in entered { break }
        let second = Task { await queue.flush(via: bob) }
        while await queue.flushRequests < 2 { await Task.yield() }  // the second flush is queued behind the first

        await queue.deleteAll()
        let loads = NSLockedBox(0)
        ABSPlaceSalt.load = { loads.update { $0 += 1 }; return Data(repeating: 7, count: 32) }
        release.yield()
        _ = await first.value
        _ = await second.value

        XCTAssertEqual(loads.value, 0)
        XCTAssertEqual(sent.value, [])
    }

    /// A flush asked for after the Delete All (a hung sync finishing, a library still open) has nothing to hash
    /// (PR #101 review, round 3).
    func testAFlushAfterDeleteAllMakesNoNewSalt() async {
        let account = annAccount
        let queue = await queue { [account] }
        await queue.deleteAll()
        let loads = NSLockedBox(0)
        ABSPlaceSalt.load = { loads.update { $0 += 1 }; return Data(repeating: 7, count: 32) }

        let flushed = await queue.flush(via: ann)

        XCTAssertTrue(flushed, "nothing to send")
        XCTAssertEqual(loads.value, 0)
        XCTAssertEqual(sent.value, [])
    }

    /// A place queued late, made before the Delete All, is refused before it is hashed (PR #101 review).
    func testAPlaceQueuedAfterDeleteAllMakesNoNewSalt() async {
        let queue = ABSProgressSyncQueue(fileURL: file, accounts: { [] })
        let before = Int64(Date().timeIntervalSince1970 * 1000) - 1
        await queue.deleteAll()
        let loads = NSLockedBox(0)
        ABSPlaceSalt.load = { loads.update { $0 += 1 }; return Data(repeating: 7, count: 32) }

        await queue.enqueue(ABSProgressUpdate(libraryItemId: "b", currentTime: 30, duration: 100, lastUpdate: before), via: ann)

        XCTAssertEqual(loads.value, 0)
        let left = await queue.isEmpty
        XCTAssertTrue(left)
    }

    /// Each enabled account sends its own places.
    func testEveryAccountsQueuedPlacesAreSent() async {
        let bob = AudiobookshelfAPI.queueTest(host: "https://other.example", name: "bob", userID: "user-bob")
        let accounts = [annAccount, ABSAccount(id: bob.auth.providerID, host: bob.host)]
        let queue = await queue { accounts }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "c", currentTime: 40, duration: 100, lastUpdate: now), via: bob)

        await DataDeletionService.sendQueuedPlaces(via: [ann, bob], queue: queue)

        XCTAssertEqual(sent.value.filter { $0.hasPrefix("PATCH") }, Array(repeating: "PATCH /api/me/progress/batch/update", count: 2))
        let left = await queue.isEmpty
        XCTAssertTrue(left)
    }
}
