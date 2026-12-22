import XCTest
@testable import AdagioStream

// Audiobookshelf E2 / yu8.3 — progress-sync payload + resume-position logic.
// The smallest checks that fail if the resume precedence or timeListened delta
// break. (Network sync/close is exercised only against a live server.)

@MainActor
final class AudiobookSyncTests: XCTestCase {

    // MARK: - Resume precedence

    func testResumePrefersExplicitOverride() {
        let r = AudioPlayerService.resumePosition(override: 900, sessionCurrentTime: 500, bookCurrentTime: 100)
        XCTAssertEqual(r, 900, accuracy: 0.001)
    }

    func testResumeFallsBackToSessionCurrentTime() {
        let r = AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: 500, bookCurrentTime: 100)
        XCTAssertEqual(r, 500, accuracy: 0.001, "server /play currentTime is the resume point")
    }

    func testResumeFallsBackToBookRecordWhenServerNil() {
        let r = AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: nil, bookCurrentTime: 100)
        XCTAssertEqual(r, 100, accuracy: 0.001)
    }

    func testResumeZeroFromScratch() {
        let r = AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: nil, bookCurrentTime: 0)
        XCTAssertEqual(r, 0, accuracy: 0.001)
    }

    // MARK: - timeListened delta

    func testTimeListenedIsForwardDelta() {
        XCTAssertEqual(AudioPlayerService.timeListened(sinceLastSynced: 100, currentGlobal: 120), 20, accuracy: 0.001)
    }

    func testTimeListenedClampsBackwardSeekToZero() {
        // Seeking backward must never report negative listen time.
        XCTAssertEqual(AudioPlayerService.timeListened(sinceLastSynced: 200, currentGlobal: 150), 0, accuracy: 0.001)
    }

    func testTimeListenedZeroWhenNoProgress() {
        XCTAssertEqual(AudioPlayerService.timeListened(sinceLastSynced: 300, currentGlobal: 300), 0, accuracy: 0.001)
    }

    // MARK: - Offline-max resume seeding (ymf.6)

    func testMaxIgnoringNilPrefersLarger() {
        // Offline reached 800; server /play resumes at an older 500 → keep 800.
        XCTAssertEqual(AudioPlayerService.maxIgnoringNil(800, 500), 800)
    }

    func testMaxIgnoringNilFallsThroughNil() {
        XCTAssertEqual(AudioPlayerService.maxIgnoringNil(nil, 500), 500)
        XCTAssertEqual(AudioPlayerService.maxIgnoringNil(800, nil), 800)
        XCTAssertNil(AudioPlayerService.maxIgnoringNil(nil, nil))
    }

    func testResumeUsesOfflineMaxOverOlderServerPosition() {
        // The offline-max is passed as sessionCurrentTime; a reconnecting live
        // session that resumed older must not rewind past it.
        let seeded = AudioPlayerService.maxIgnoringNil(800, 500)
        let r = AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: seeded, bookCurrentTime: 100)
        XCTAssertEqual(r, 800, accuracy: 0.001)
    }

    // MARK: - Offline episode resume (beads_mobilemusic-uxc kickback)
    //
    // Mirrors the exact derivation `playDownloadedEpisode` performs: a
    // manifest-reconstructed `ABSEpisodeDTO` (built by the offline browser
    // with no network fetch) carries `userMediaProgress == nil`, so
    // `bookCurrentTime` is always 0 — the offline progress queue, looked up
    // via the episode-aware `pendingPosition(forBook:episodeId:)`, is the only
    // reachable source of a resume position. Uses a disposable on-disk queue
    // (same pattern as `ABSProgressSyncQueueTests`) — deterministic, no
    // network, no mocked VLC/session machinery.

    func testReconstructedEpisodeResumesFromMatchingQueueEntry() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("abs-queue-resume-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let queue = ABSProgressSyncQueue(fileURL: tmp)
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "show-1", episodeId: "ep-1", currentTime: 640, duration: 1800), via: .queueTest())

        let offlinePending = await queue.pendingPosition(forBook: "show-1", episodeId: "ep-1", via: .queueTest())
        let resume = AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: offlinePending, bookCurrentTime: 0)
        XCTAssertEqual(resume, 640, accuracy: 0.001, "reconstructed episode + matching queue entry resumes there")
    }

    func testReconstructedEpisodeIgnoresADifferentEpisodesQueuedProgress() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("abs-queue-resume-collision-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let queue = ABSProgressSyncQueue(fileURL: tmp)
        // Only a DIFFERENT episode of the same show has queued progress.
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "show-1", episodeId: "ep-2", currentTime: 900, duration: 1800), via: .queueTest())

        let offlinePending = await queue.pendingPosition(forBook: "show-1", episodeId: "ep-1", via: .queueTest())
        let resume = AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: offlinePending, bookCurrentTime: 0)
        XCTAssertEqual(resume, 0, accuracy: 0.001, "must not pick up a different episode's queued progress")
    }

    func testReconstructedEpisodeResumesAtZeroWithNoProgressAnywhere() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("abs-queue-resume-empty-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let queue = ABSProgressSyncQueue(fileURL: tmp)

        let offlinePending = await queue.pendingPosition(forBook: "show-1", episodeId: "ep-1", via: .queueTest())
        let resume = AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: offlinePending, bookCurrentTime: 0)
        XCTAssertEqual(resume, 0, accuracy: 0.001)
    }

    // MARK: - Offline resume precedence with the local download record (uxi)
    //
    // playDownloadedAudiobook/playDownloadedEpisode now seed `sessionCurrentTime`
    // as `maxIgnoringNil(queuePosition, record.currentTime)` — the same
    // `maxIgnoringNil` idiom ymf.6 already uses for queue-vs-server, applied to
    // queue-vs-local-record so an item last played ONLINE (record has a
    // position, queue is empty) still resumes correctly offline. Full
    // precedence: explicit override > max(queue, record) > userMediaProgress > 0.

    func testOfflineResumePrefersExplicitOverrideOverQueueAndRecord() {
        let seeded = AudioPlayerService.maxIgnoringNil(300, 700)
        let r = AudioPlayerService.resumePosition(override: 999, sessionCurrentTime: seeded, bookCurrentTime: 50)
        XCTAssertEqual(r, 999, accuracy: 0.001)
    }

    func testOfflineResumeRecordNewerThanQueue() {
        // Last play was online (record has 900), an OLDER offline queue entry
        // (300) is still pending flush — the record must win.
        let seeded = AudioPlayerService.maxIgnoringNil(300, 900)
        let r = AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: seeded, bookCurrentTime: 50)
        XCTAssertEqual(r, 900, accuracy: 0.001, "the local record's newer online-play position must not be rewound by a stale queue entry")
    }

    func testOfflineResumeQueueNewerThanRecord() {
        // A fresh offline session (queue 950) hasn't flushed to the record yet
        // (record still at the last online position, 400) — the queue must win.
        let seeded = AudioPlayerService.maxIgnoringNil(950, 400)
        let r = AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: seeded, bookCurrentTime: 50)
        XCTAssertEqual(r, 950, accuracy: 0.001)
    }

    func testOfflineResumeFallsBackToUserMediaProgressWhenNeitherQueueNorRecordExist() {
        let seeded = AudioPlayerService.maxIgnoringNil(nil, nil)
        let r = AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: seeded, bookCurrentTime: 50)
        XCTAssertEqual(r, 50, accuracy: 0.001, "no queue and no record (e.g. never played) falls back to userMediaProgress")
    }

    func testOfflineResumeUsesRecordAloneWhenQueueEmpty() {
        // The exact online-only-played scenario this bead closes: no queue
        // entry exists (last play was online), only the local record has a
        // position.
        let seeded = AudioPlayerService.maxIgnoringNil(nil, 640)
        let r = AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: seeded, bookCurrentTime: 0)
        XCTAssertEqual(r, 640, accuracy: 0.001)
    }
}

// MARK: - beads_mobilemusic-jl5g: a place goes only to its own account on its own server

final class ABSPlaceOwnerTests: XCTestCase {
    private var file: URL!
    /// Item IDs of each batch sent, by server.
    private let sent = NSLockedBox<[String: [[String]]]>([:])

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("abs-owner-\(UUID().uuidString).json")
        MockURLProtocolHandler.reset()
        MockURLProtocolHandler.responder = { [sent] request in
            let body = Self.body(of: request)
            sent.update { $0[request.url?.host ?? "", default: []].append(body.map { "\($0["libraryItemId"] ?? "")" }) }
            XCTAssertFalse(body.contains { $0["owner"] != nil }, "the owner is never sent")
            return .init(json: "{}")
        }
    }

    override func tearDown() {
        MockURLProtocolHandler.reset()
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: file.appendingPathExtension("locked"))
    }

    private func queue(accounts: Int = 2) -> ABSProgressSyncQueue {
        ABSProgressSyncQueue(fileURL: file, accountCount: { accounts })
    }

    private func place(_ item: String, at time: Double = 10, updated: Int64 = 1) -> ABSProgressUpdate {
        ABSProgressUpdate(libraryItemId: item, currentTime: time, duration: 1000, lastUpdate: updated)
    }

    private nonisolated static func body(of request: URLRequest) -> [[String: Any]] {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
    }

    func testAPlaceGoesOnlyToItsOwnAccount() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")  // same server
        let elsewhere = AudiobookshelfAPI.queueTest(host: "https://other.example", name: "ann", userID: "user-ann")
        let queue = queue()
        await queue.enqueue(place("b"), via: ann)

        let toBob = await queue.flush(via: bob)
        let toElsewhere = await queue.flush(via: elsewhere)
        XCTAssertTrue(toBob && toElsewhere, "nothing of theirs to send")
        XCTAssertEqual(sent.value, [:])
        let forBob = await queue.pendingPosition(forBook: "b", via: bob)
        let forElsewhere = await queue.pendingPosition(forBook: "b", via: elsewhere)
        XCTAssertNil(forBob)
        XCTAssertNil(forElsewhere)

        let toAnn = await queue.flush(via: ann)
        XCTAssertTrue(toAnn)
        XCTAssertEqual(sent.value, ["abs.example": [["b"]]])
        let left = await queue.isEmpty
        XCTAssertTrue(left)
    }

    /// Deleted and added again, on a new phone, or signed in with single sign-on: the same user.
    func testTheSameUserAddedAgainGetsThePlace() async {
        let before = AudiobookshelfAPI.queueTest(name: "Ann", userID: "user-ann")
        let byID = AudiobookshelfAPI.queueTest(name: "", userID: "user-ann")
        let noToken = AudiobookshelfAPI.queueTest(name: "Ann")
        let byName = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let queue = queue()
        await queue.enqueue(place("b", at: 30), via: before)
        await queue.enqueue(place("c", at: 40), via: noToken)
        let b = await queue.pendingPosition(forBook: "b", via: byID)
        let c = await queue.pendingPosition(forBook: "c", via: byName)
        XCTAssertEqual(b, 30)
        XCTAssertEqual(c, 40, "a place saved before the token was there")
        await queue.flush(via: byName)
        XCTAssertEqual(sent.value["abs.example"]?.flatMap { $0 }.sorted(), ["b", "c"])
    }

    func testTwoUsersOfOneServerKeepTheirOwnPlaces() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")
        let queue = queue()
        await queue.enqueue(place("b", at: 100, updated: 1), via: ann)
        await queue.enqueue(place("b", at: 200, updated: 2), via: bob)
        let forAnn = await queue.pendingPosition(forBook: "b", via: ann)
        let forBob = await queue.pendingPosition(forBook: "b", via: bob)
        XCTAssertEqual(forAnn, 100)
        XCTAssertEqual(forBob, 200)

        await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "b"), before: Date(), via: bob)
        let annKept = await queue.pendingPosition(forBook: "b", via: ann)
        let bobGone = await queue.pendingPosition(forBook: "b", via: bob)
        XCTAssertEqual(annKept, 100, "Bob's sync says nothing about Ann's place")
        XCTAssertNil(bobGone)
    }

    /// A version before 287 stored no owner.
    func testAPlaceFromAnOlderVersion() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let legacy = #"[{"libraryItemId":"old","currentTime":70,"duration":1000,"progress":0.07,"isFinished":false,"lastUpdate":1}]"#
        try Data(legacy.utf8).write(to: file)

        let two = queue(accounts: 2)
        let whose = await two.pendingPosition(forBook: "old", via: ann)
        XCTAssertNil(whose, "with two accounts it could be the other one's")
        await two.flush(via: ann)
        XCTAssertEqual(sent.value, [:])
        let kept = await two.snapshot()
        XCTAssertEqual(kept.map(\.libraryItemId), ["old"], "kept for when it is clear whose it is")

        let one = queue(accounts: 1)
        let resumed = await one.pendingPosition(forBook: "old", via: ann)
        XCTAssertEqual(resumed, 70)
        await one.flush(via: ann)
        XCTAssertEqual(sent.value, ["abs.example": [["old"]]])
    }

    /// iOS can end the app before the first unlock: what changed meanwhile is in a file it can write then.
    func testPlacesAndSyncsWhileLockedOutliveTheApp() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let stored = queue()
        await stored.enqueue(place("b", at: 20, updated: 1), via: ann)
        await stored.enqueue(place("c", at: 5, updated: 1), via: ann)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)  // locked

        let locked = queue()  // a start before the first unlock
        await locked.enqueue(place("n", at: 60, updated: 2), via: ann)
        await locked.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "b"), before: Date(), via: ann)
        let written = try String(contentsOf: file.appendingPathExtension("locked"), encoding: .utf8)
        for login in ["ann", "user-ann", "abs.example", "token"] { XCTAssertFalse(written.contains(login), login) }

        let restarted = queue()  // ended by iOS, started again, still locked
        let place = await restarted.pendingPosition(forBook: "n", via: ann)
        XCTAssertEqual(place, 60)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        await restarted.flush(via: ann)
        XCTAssertEqual(sent.value["abs.example"]?.flatMap { $0 }.sorted(), ["c", "n"], "never the older place of b")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.appendingPathExtension("locked").path))
    }
}

/// A value several threads change.
final class NSLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

extension AudiobookshelfAPI {
    /// A made-up account for queue tests; `userID` goes in its token, as Audiobookshelf does.
    static func queueTest(host: String = "https://abs.example", name: String = "ann", userID: String? = nil) -> AudiobookshelfAPI {
        let url = URL(string: host)!
        let payload = userID.map { Data(#"{"userId":"\#($0)","type":"access"}"#.utf8).base64EncodedString() }
        let token = payload.map { "eyJhbGciOiJIUzI1NiJ9.\($0.replacingOccurrences(of: "=", with: "")).c2lnbmF0dXJl" } ?? "token"
        let auth = AudiobookshelfAuth(
            host: url, username: name, password: "p", providerID: "queue-test", session: MockURLProtocolHandler.makeSession(),
            loadTokens: { _ in .init(accessToken: token, refreshToken: "r") }, saveTokens: { _, _ in }, clearTokens: { _ in }
        )
        return AudiobookshelfAPI(host: url, auth: auth)
    }
}
