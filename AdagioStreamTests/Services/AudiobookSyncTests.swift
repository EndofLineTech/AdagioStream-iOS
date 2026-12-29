import CryptoKit
import UIKit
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

    /// Within 10 s of its end an item is finished and starts over, as on Android (beads_mobilemusic-oe4u).
    func testResumeStartsOverWithinTenSecondsOfTheEnd() {
        XCTAssertEqual(AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: 3591, bookCurrentTime: 0, total: 3600), 0)
        XCTAssertEqual(AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: 3589, bookCurrentTime: 0, total: 3600), 3589)
        // A chosen 3595 is kept, a saved 3595 starts over; a chosen one only at the very end.
        XCTAssertEqual(AudioPlayerService.resumePosition(override: 3595, sessionCurrentTime: 3595, bookCurrentTime: 3595, total: 3600), 3595)
        XCTAssertEqual(AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: 3595, bookCurrentTime: 3595, total: 3600), 0)
        XCTAssertEqual(AudioPlayerService.resumePosition(override: 3599.5, sessionCurrentTime: nil, bookCurrentTime: 0, total: 3600), 0)
    }

    /// An unknown (0) length keeps every place (beads_mobilemusic-oe4u).
    func testResumeKeepsThePlaceWhenTheLengthIsUnknown() {
        XCTAssertEqual(AudioPlayerService.resumePosition(override: nil, sessionCurrentTime: 500, bookCurrentTime: 0, total: 0), 500)
        XCTAssertEqual(AudioPlayerService.resumePosition(override: 900, sessionCurrentTime: 500, bookCurrentTime: 0, total: 0), 900)
    }

    // MARK: - timeListened delta

    func testTimeListenedIsForwardDelta() {
        XCTAssertEqual(AudioPlayerService.timeListened(from: 100, to: 120, rate: 1, elapsed: 30), 20, accuracy: 0.001)
    }

    func testTimeListenedClampsBackwardSeekToZero() {
        // Seeking backward must never report negative listen time.
        XCTAssertEqual(AudioPlayerService.timeListened(from: 200, to: 150, rate: 1, elapsed: 30), 0, accuracy: 0.001)
    }

    func testTimeListenedZeroWhenNoProgress() {
        XCTAssertEqual(AudioPlayerService.timeListened(from: 300, to: 300, rate: 1, elapsed: 30), 0, accuracy: 0.001)
    }

    /// parity-b0w: listened is real time. At 2x, 40 s of the book are 20 s; never more than the time gone by.
    func testTimeListenedIsRealTime() {
        XCTAssertEqual(AudioPlayerService.timeListened(from: 100, to: 140, rate: 2, elapsed: 25), 20, accuracy: 0.001)
        XCTAssertEqual(AudioPlayerService.timeListened(from: 0, to: 3600, rate: 1, elapsed: 5), 5, accuracy: 0.001)
    }

    // MARK: - parity-plk: finished within 10 s of the end, one rule

    func testAnItemIsFinishedOnlyWithinTenSecondsOfItsEnd() {
        XCTAssertFalse(AudioPlayerService.isItemEnd(3570, length: 3600), "30 s left of 60 min")
        XCTAssertTrue(AudioPlayerService.isItemEnd(3590, length: 3600))
        XCTAssertTrue(AudioPlayerService.isItemEnd(3600, length: 3600))
        XCTAssertFalse(AudioPlayerService.isItemEnd(0, length: 0), "an unknown length")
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

    // MARK: - gsvg: the library cache's book.currentTime has no owner

    private func download(place: TimeInterval?, by users: [String]) -> AudiobookDownloadRecord {
        var d = AudiobookDownloadRecord(id: "book-1", title: "T", status: .completed, files: [], chapters: [],
                                        createdAt: 0, updatedAt: 0, currentTime: place, accountID: "account-a")
        d.placeUser = place == nil ? nil : AudiobookDownloadRecord.placeUser(for: users)
        return d
    }

    func testDownloadedBookNeverResumesAtCachedBookPlace() throws {
        // The cache row (keyed by book id only) holds Ann's 500; Bob has no place of his own.
        let cached = Audiobook(id: "book-1", libraryItemId: "book-1", libraryId: "lib", title: "T", duration: 1000, currentTime: 500, updatedAt: 0)
        let r = AudioPlayerService.downloadedBookResume(override: nil, pending: nil, download: download(place: nil, by: []), users: ["id bob"], total: try XCTUnwrap(cached.duration))
        XCTAssertEqual(r, 0, accuracy: 0.001, "no per-user place and no queue: start at 0, never the cache's 500")
    }

    func testDownloadedBookIgnoresAnotherUsersDownloadPlace() {
        let r = AudioPlayerService.downloadedBookResume(override: nil, pending: nil, download: download(place: 500, by: ["id ann"]), users: ["id bob"], total: 1000)
        XCTAssertEqual(r, 0, accuracy: 0.001)
    }

    func testDownloadedBookResumesAtQueuedPlaceWithoutPerUserPlace() {
        let r = AudioPlayerService.downloadedBookResume(override: nil, pending: ABSProgressUpdate(libraryItemId: "book-1", currentTime: 320, duration: 1000), download: download(place: nil, by: []), users: ["id bob"], total: 1000)
        XCTAssertEqual(r, 320, accuracy: 0.001)
    }

    func testDownloadedBookResumesAtOwnPlace() {
        let r = AudioPlayerService.downloadedBookResume(override: nil, pending: nil, download: download(place: 640, by: ["id bob"]), users: ["id bob"], total: 1000)
        XCTAssertEqual(r, 640, accuracy: 0.001)
    }

    // MARK: - beads_mobilemusic-no7b: an episode's list place never beats its queued or saved place

    /// Offline tap on a row loaded at 10:00, heard offline to 30:00 (queued): 30:00.
    func testAnEpisodeStartsAtItsQueuedPlaceNotTheListsOlderOne() {
        XCTAssertEqual(AudioPlayerService.episodeResume(here: nil, pending: 1800, saved: nil, listPlace: 600, total: 3600), 1800)
        XCTAssertEqual(AudioPlayerService.episodeResume(here: nil, pending: 1800, saved: 600, listPlace: 600, total: 3600), 1800, "the server's older place neither")
    }

    /// The download's saved place (or the server's) beats the list's older one too.
    func testAnEpisodeStartsAtItsSavedPlaceNotTheListsOlderOne() {
        XCTAssertEqual(AudioPlayerService.episodeResume(here: nil, pending: nil, saved: 1800, listPlace: 600, total: 3600), 1800)
        XCTAssertEqual(AudioPlayerService.episodeResume(here: nil, pending: 900, saved: 1800, listPlace: 600, total: 3600), 1800, "the later of queued and saved, as books")
    }

    /// The list's place only when nothing else is there; the place heard here wins; near the end it starts over.
    func testAnEpisodesListPlaceIsTheLastResort() {
        XCTAssertEqual(AudioPlayerService.episodeResume(here: nil, pending: nil, saved: nil, listPlace: 600, total: 3600), 600)
        XCTAssertEqual(AudioPlayerService.episodeResume(here: nil, pending: nil, saved: nil, listPlace: nil, total: 3600), 0)
        XCTAssertEqual(AudioPlayerService.episodeResume(here: 2000, pending: 1800, saved: nil, listPlace: 600, total: 3600), 2000)
        XCTAssertEqual(AudioPlayerService.episodeResume(here: nil, pending: 3595, saved: nil, listPlace: 600, total: 3600), 0)
    }

    // MARK: - parity-txt: an offline open starts from the newest place by time (Android's offlineStart)

    private func list(_ time: Double?, at: Int64?, finished: Bool = false) -> ABSMediaProgressDTO {
        ABSMediaProgressDTO(currentTime: time, isFinished: finished, lastUpdate: at)
    }

    /// Heard to 30:00 on another device, the list here shows it; the download's own place is 10:00, older.
    func testANewerListPlaceBeatsAnOlderLocalOne() {
        XCTAssertEqual(AudioPlayerService.offlineStart(local: 600, localAt: 1_000, list: list(1800, at: 2_000)), 1800)
    }

    /// This device's own newer listening is never rewound (parity-7nc); a tie keeps it too.
    func testANewerOrEqualLocalPlaceBeatsTheList() {
        XCTAssertEqual(AudioPlayerService.offlineStart(local: 1800, localAt: 3_000, list: list(600, at: 2_000)), 1800)
        XCTAssertEqual(AudioPlayerService.offlineStart(local: 1800, localAt: 2_000, list: list(600, at: 2_000)), 1800)
    }

    /// Only timed places are compared, and a finished list place changes nothing.
    func testAnUntimedOrFinishedListPlaceLeavesTheLocalOne() {
        XCTAssertEqual(AudioPlayerService.offlineStart(local: 600, localAt: 1_000, list: list(1800, at: nil)), 600)
        XCTAssertEqual(AudioPlayerService.offlineStart(local: 600, localAt: 1_000, list: list(nil, at: 2_000)), 600)
        XCTAssertEqual(AudioPlayerService.offlineStart(local: 600, localAt: 1_000, list: list(1800, at: 2_000, finished: true)), 600)
        XCTAssertEqual(AudioPlayerService.offlineStart(local: 600, localAt: nil, list: list(1800, at: 2_000)), 600)
        XCTAssertEqual(AudioPlayerService.offlineStart(local: 600, localAt: 1_000, list: nil), 600)
    }

    /// With no place of its own, a timed list place is used.
    func testWithNoLocalPlaceTheListPlaceIsUsed() {
        XCTAssertEqual(AudioPlayerService.offlineStart(local: nil, localAt: nil, list: list(1800, at: 2_000)), 1800)
        XCTAssertNil(AudioPlayerService.offlineStart(local: nil, localAt: nil, list: list(1800, at: 2_000, finished: true)))
    }

    /// The local place: queued (its lastUpdate), else the one heard here (now), else the download's (its row's
    /// updatedAt, seconds, rounded up so it can only err newer).
    func testTheLocalPlaceIsQueuedThenHeardHereThenTheDownloads() throws {
        let queued = ABSProgressUpdate(libraryItemId: "b", currentTime: 900, duration: 3600, lastUpdate: 5_000)
        let now = Date(timeIntervalSince1970: 100)
        let a = try XCTUnwrap(AudioPlayerService.offlineLocal(pending: queued, here: 1000, saved: 1100, savedAt: 9, now: now))
        XCTAssertEqual(a.place, 900); XCTAssertEqual(a.at, 5_000)
        let b = try XCTUnwrap(AudioPlayerService.offlineLocal(pending: nil, here: 1000, saved: 1100, savedAt: 9, now: now))
        XCTAssertEqual(b.place, 1000); XCTAssertEqual(b.at, 100_000)
        let c = try XCTUnwrap(AudioPlayerService.offlineLocal(pending: nil, here: nil, saved: 1100, savedAt: 9, now: now))
        XCTAssertEqual(c.place, 1100); XCTAssertEqual(c.at, 10_000)
        XCTAssertNil(AudioPlayerService.offlineLocal(pending: nil, here: nil, saved: nil, savedAt: 9, now: now))
    }

    /// The place heard here, newer than the list's, wins over it.
    func testAnInMemoryPlaceNewerThanTheListWins() throws {
        let now = Date(timeIntervalSince1970: 100)
        let local = try XCTUnwrap(AudioPlayerService.offlineLocal(pending: nil, here: 1000, saved: 600, savedAt: 1, now: now))
        XCTAssertEqual(AudioPlayerService.offlineStart(local: local.place, localAt: local.at, list: list(1800, at: 50_000)), 1000)
    }

    /// A book row's list place: lastUpdate 0 is no time.
    func testABooksListPlaceHasNoTimeWhenUnknown() {
        let book = Audiobook(id: "b", libraryItemId: "b", libraryId: "L", title: "T", currentTime: 60, isFinished: true, lastUpdate: 0, updatedAt: 0)
        XCTAssertNil(book.listPlace.lastUpdate)
        XCTAssertEqual(book.listPlace.currentTime, 60)
        XCTAssertEqual(book.listPlace.isFinished, true)
    }
}

// MARK: - beads_mobilemusic-jl5g: a place goes only to its own account on its own server

final class ABSPlaceOwnerTests: XCTestCase {
    private var file: URL!
    /// Item IDs of each batch sent, by server.
    private let sent = NSLockedBox<[String: [[String]]]>([:])
    /// The Audiobookshelf accounts on the phone.
    private let accounts = NSLockedBox<[ABSAccount]>([])

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("abs-owner-\(UUID().uuidString).json")
        ABSPlaceSalt.useFixedForTests()
        MockURLProtocolHandler.reset()
        MockURLProtocolHandler.responder = { [sent] request in
            if request.httpMethod == "GET" {  // whether the server has the item: only abs.example has them
                let item = request.url?.lastPathComponent ?? ""
                return request.url?.host?.hasPrefix("abs.example") == true ? .init(json: #"{"id":"\#(item)"}"#) : .init(json: "{}", statusCode: 404)
            }
            let body = Self.body(of: request)
            sent.update { $0[request.url?.host ?? "", default: []].append(body.map { "\($0["libraryItemId"] ?? "")" }) }
            XCTAssertFalse(body.contains { $0["owner"] != nil }, "the owner is never sent")
            return .init(json: "{}")
        }
    }

    override func tearDown() {
        MockURLProtocolHandler.reset()
        try? FileManager.default.removeItem(at: file)
        ABSPlaceSalt.restoreForTests()
    }

    private func queue(_ apis: [AudiobookshelfAPI]) -> ABSProgressSyncQueue {
        have(apis)
        return ABSProgressSyncQueue(fileURL: file, accounts: { [accounts] in accounts.value })
    }

    /// The accounts on the phone are now these.
    private func have(_ apis: [AudiobookshelfAPI]) {
        accounts.update { $0 = apis.map { ABSAccount(id: $0.auth.providerID, host: $0.host) } }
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
        let queue = queue([ann, bob, elsewhere])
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

    /// parity-nwl: moved to the background, every account's queued places go, each only to its own
    /// account. A deleted account's places are not sent: they stay queued.
    func testEveryAccountsPlacesGoWhenTheAppMovesToTheBackground() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(host: "https://abs.example.net", name: "bob", userID: "user-bob")
        let gone = AudiobookshelfAPI.queueTest(host: "https://abs.example.org", name: "cy", userID: "user-cy")
        let queue = queue([ann, bob, gone])
        await queue.enqueue(place("a"), via: ann)
        await queue.enqueue(place("b"), via: bob)
        await queue.enqueue(place("c"), via: gone)
        have([ann, bob])  // gone is deleted

        await AudioPlayerService.flushQueuedPlaces(queue: queue) { id in [ann, bob].first { $0.auth.providerID == id }.map { ($0, true) } }
        XCTAssertEqual(sent.value, ["abs.example": [["a"]], "abs.example.net": [["b"]]])
        let left = await queue.pendingPosition(forBook: "c", via: gone)
        XCTAssertNotNil(left, "a deleted account's place isn't sent")

        await AudioPlayerService.flushQueuedPlaces(queue: queue) { id in [ann, bob].first { $0.auth.providerID == id }.map { ($0, true) } }
        XCTAssertEqual(sent.value.values.map(\.count), [1, 1], "nothing sent twice")
    }

    /// parity-nwl: a switched-off account's places aren't sent on a background move, and in offline
    /// mode none are (Android's sendAllQueuedPlaces).
    func testASwitchedOffAccountsPlacesStayOnABackgroundMove() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let off = AudiobookshelfAPI.queueTest(host: "https://abs.example.net", name: "bob", userID: "user-bob")
        let queue = queue([ann, off])
        await queue.enqueue(place("a"), via: ann)
        await queue.enqueue(place("b"), via: off)
        let accounts = { (id: String) in [(ann, true), (off, false)].first { $0.0.auth.providerID == id } }

        await AudioPlayerService.flushQueuedPlaces(queue: queue, offline: true, account: accounts)
        XCTAssertEqual(sent.value, [:], "nothing in offline mode")

        await AudioPlayerService.flushQueuedPlaces(queue: queue, account: accounts)
        XCTAssertEqual(sent.value, ["abs.example": [["a"]]])
        let left = await queue.pendingPosition(forBook: "b", via: off)
        XCTAssertNotNil(left, "a switched-off account's place stays queued")
    }

    /// Deleted and added again, on a new phone, or signed in with single sign-on: the same user.
    /// Also while the account the place was played with is still there: the newest place is theirs
    /// on either (Android's rule, beads_adagio-e9h7; beads_mobilemusic-piby).
    func testTheSameUserAddedAgainGetsThePlace() async {
        let before = AudiobookshelfAPI.queueTest(name: "Ann", userID: "user-ann")
        let byID = AudiobookshelfAPI.queueTest(name: "", userID: "user-ann")
        let byName = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let queue = queue([before, byID])
        await queue.enqueue(place("b", at: 30), via: before)
        let whileThere = await queue.pendingPosition(forBook: "b", via: byID)
        XCTAssertEqual(whileThere, 30, "the same user's other account on that server")

        have([byID, byName])
        let b = await queue.pendingPosition(forBook: "b", via: byID)
        XCTAssertEqual(b, 30)
        await queue.flush(via: byName)
        XCTAssertEqual(sent.value["abs.example"]?.flatMap { $0 }, ["b"])
    }

    /// A place saved before the token was there is its own account's.
    func testAPlaceSavedBeforeTheTokenWasThere() async {
        let noToken = AudiobookshelfAPI.queueTest(name: "Ann", account: "ann")
        let withToken = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "ann")
        let queue = queue([withToken])
        await queue.enqueue(place("c", at: 40), via: noToken)
        let c = await queue.pendingPosition(forBook: "c", via: withToken)
        XCTAssertEqual(c, 40)
    }

    /// A user known by name only: a server with the same key could be another one, with another
    /// user of that name. And a server with no key is never the same one (second review point 6).
    func testAPlaceOwnedByANameOnlyStaysWithItsAccount() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann")
        let sameName = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let queue = queue([ann, sameName])
        await queue.enqueue(place("b", at: 30), via: ann)
        have([sameName])
        let theirs = await queue.pendingPosition(forBook: "b", via: sameName)
        XCTAssertNil(theirs)

        let noKey = AudiobookshelfAPI.queueTest(host: "http:abs", name: "ann", userID: "user-ann")
        XCTAssertEqual(ABSPlaceOwner.server(noKey.host), "")
        await queue.enqueue(place("c", at: 30), via: noKey)
        let snapshot = await queue.snapshot()
        let stored = try XCTUnwrap(snapshot.first { $0.libraryItemId == "c" })
        XCTAssertNil(stored.owner, "no key: only its own account")
    }

    func testTwoUsersOfOneServerKeepTheirOwnPlaces() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")
        let queue = queue([ann, bob])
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

    /// beads_mobilemusic-eaqw: an online episode open starts at the newer of the server's place and this user's
    /// queued one, as a book's; never another user's queued place. The lookup and rule `playPodcastEpisode` uses.
    @MainActor func testAnOnlineEpisodeOpensAtThisUsersQueuedPlaceOnly() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")
        let queue = queue([ann, bob])
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "show", episodeId: "ep", currentTime: 1800, duration: 3600, lastUpdate: 2), via: ann)
        let forAnn = await queue.pendingPosition(forBook: "show", episodeId: "ep", via: ann)
        let forBob = await queue.pendingPosition(forBook: "show", episodeId: "ep", via: bob)
        XCTAssertEqual(AudioPlayerService.episodeResume(here: nil, pending: forAnn, saved: 600, listPlace: 600, total: 3600), 1800, "Ann's queued place beats the server's older one")
        XCTAssertEqual(AudioPlayerService.episodeResume(here: nil, pending: forAnn, saved: 2400, listPlace: 600, total: 3600), 2400, "the server's newer place beats it")
        XCTAssertNil(forBob)
        XCTAssertEqual(AudioPlayerService.episodeResume(here: nil, pending: forBob, saved: 600, listPlace: 600, total: 3600), 600, "Bob never opens at Ann's place")
    }

    /// A version before 287 stored no owner. It is an account's while no other account is on its
    /// host, and goes only to a server that has the item (Android's rule, second review point 7).
    func testAPlaceFromAnOlderVersion() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(host: "https://abs.example:8443", name: "bob", userID: "user-bob")
        let elsewhere = AudiobookshelfAPI.queueTest(host: "https://other.example", name: "cy", userID: "user-cy")
        let legacy = #"[{"libraryItemId":"old","currentTime":70,"duration":1000,"progress":0.07,"isFinished":false,"lastUpdate":1}]"#
        try Data(legacy.utf8).write(to: file)

        let queue = queue([ann, bob, elsewhere])
        let whose = await queue.pendingPosition(forBook: "old", via: ann)
        XCTAssertNil(whose, "another account on the same host: it could be the other one's")
        await queue.flush(via: ann)
        await queue.flush(via: bob)
        XCTAssertEqual(sent.value, [:])
        let kept = await queue.snapshot()
        XCTAssertEqual(kept.map(\.libraryItemId), ["old"], "kept for when it is clear whose it is")

        have([ann, elsewhere])
        let resumed = await queue.pendingPosition(forBook: "old", via: ann)
        XCTAssertEqual(resumed, 70)
        await queue.flush(via: elsewhere)
        XCTAssertEqual(sent.value, [:], "that server doesn't have the item")
        await queue.flush(via: ann)
        XCTAssertEqual(sent.value, ["abs.example": [["old"]]])
    }

    /// A place stored by an older version, while there are two accounts on one server: the newer
    /// place Ann's server took must not be set back by it once Bob's account is gone, also after
    /// a restart (second review point 1).
    func testAnOldPlaceASyncPassedOverNeverSetsThatServerBack() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")
        let legacy = #"[{"libraryItemId":"old","currentTime":70,"duration":1000,"progress":0.07,"isFinished":false,"lastUpdate":1}]"#
        try Data(legacy.utf8).write(to: file)
        let queue = queue([ann, bob])
        await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "old"), before: Date(timeIntervalSince1970: 1), via: ann)

        have([ann])
        for running in [queue, ABSProgressSyncQueue(fileURL: file, accounts: { [accounts] in accounts.value })] {
            let resumed = await running.pendingPosition(forBook: "old", via: ann)
            XCTAssertNil(resumed)
            await running.flush(via: ann)
            XCTAssertEqual(sent.value, [:])
        }
    }

    /// Both accounts removed and the server added again: a new account ID, but the same server,
    /// whose newer place the old one must still not set back (beads_mobilemusic-c2s7, Android a7to).
    func testAnOldPlaceASyncPassedOverStaysBackWhenTheServerIsAddedAgain() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")
        let legacy = #"[{"libraryItemId":"old","currentTime":1,"duration":1000,"progress":0.001,"isFinished":false,"lastUpdate":1}]"#
        try Data(legacy.utf8).write(to: file)
        let queue = queue([ann, bob])
        await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "old"), before: Date(timeIntervalSince1970: 1), via: ann)

        let again = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "ann-added-again")
        have([again])
        for running in [queue, ABSProgressSyncQueue(fileURL: file, accounts: { [accounts] in accounts.value })] {
            let resumed = await running.pendingPosition(forBook: "old", via: again)
            XCTAssertNil(resumed)
            await running.flush(via: again)
            XCTAssertEqual(sent.value, [:])
        }
    }

    /// A mark by account ID, as build 287 wrote, becomes the server's while that account is there.
    func testAMarkByAccountIDBecomesTheServers() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let marked = #"[{"libraryItemId":"old","currentTime":1,"duration":1000,"progress":0.001,"isFinished":false,"lastUpdate":1,"notFor":["\#(ann.auth.providerID)"]}]"#
        try Data(marked.utf8).write(to: file)
        let queue = queue([ann])
        let annResumes = await queue.pendingPosition(forBook: "old", via: ann)
        XCTAssertNil(annResumes)

        let again = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "ann-added-again")
        have([again])
        let resumed = await queue.pendingPosition(forBook: "old", via: again)
        XCTAssertNil(resumed)
        await queue.flush(via: again)
        XCTAssertEqual(sent.value, [:])
    }

    /// A place queued by build 287 under a host with a dot at the end: its owner hash has the dot, and
    /// it is still its account's to resume and send (second review of PR #62, F-A).
    func testAPlaceQueuedUnderAHostWithADotStaysItsAccounts() async throws {
        let ann = AudiobookshelfAPI.queueTest(host: "https://abs.example.", name: "ann", userID: "user-ann")
        let owner = await ann.placeOwner()
        var stored = place("b", at: 30)
        stored.account = owner.account
        stored.owner = ABSPlaceOwner(account: owner.account, server: "abs.example.", users: owner.users).key(for: "b")
        try JSONEncoder().encode([stored]).write(to: file)
        let queue = queue([ann])
        let resumed = await queue.pendingPosition(forBook: "b", via: ann)
        XCTAssertEqual(resumed, 30)
        await queue.flush(via: ann)
        XCTAssertEqual(sent.value, ["abs.example.": [["b"]]])
    }

    /// Two accounts' marks by ID on one server become that server's mark once, not twice (review of PR #62, B6).
    func testMarksOfOneServerAreKeptOnce() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")
        let marked = #"[{"libraryItemId":"old","currentTime":1,"duration":1000,"progress":0.001,"isFinished":false,"lastUpdate":1,"notFor":["\#(ann.auth.providerID)","\#(bob.auth.providerID)"]}]"#
        try Data(marked.utf8).write(to: file)
        let queue = queue([ann, bob])
        _ = await queue.pendingPosition(forBook: "old", via: ann)
        let marks = await queue.snapshot().first?.notFor
        XCTAssertEqual(marks?.count, 1)
    }

    /// Two flushes of one account at once send its places once: between them the server may take
    /// a newer place, which the second one would set back (second review point 4).
    func testTwoFlushesAtOnceSendOnce() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let queue = queue([ann])
        await queue.enqueue(place("b", at: 30), via: ann)
        async let first = queue.flush(via: ann)
        async let second = queue.flush(via: ann)
        _ = await (first, second)
        XCTAssertEqual(sent.value, ["abs.example": [["b"]]])
    }

    /// A sync that hangs and fails after a newer one went through: the server must not be set back
    /// by the older place (review of PR #58, point 1).
    func testAnOlderPlaceIsRefusedOnceTheServerHasANewerOne() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")
        let queue = queue([ann, bob])
        await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "b"), before: Date(timeIntervalSince1970: 1), via: ann)  // 1000
        await queue.enqueue(place("b", at: 10, updated: 4), via: ann)  // the first sync fails at last
        let refused = await queue.pendingPosition(forBook: "b", via: ann)
        XCTAssertNil(refused, "older than what the server took")
        await queue.enqueue(place("b", at: 10, updated: 4), via: bob)
        let bobs = await queue.pendingPosition(forBook: "b", via: bob)
        XCTAssertEqual(bobs, 10, "Bob's server has no place of his")

        await queue.enqueue(place("c", at: 50, updated: 9), via: ann)
        await queue.flush(via: ann)
        await queue.enqueue(place("c", at: 20, updated: 8), via: ann)  // failed before the flush
        let afterFlush = await queue.pendingPosition(forBook: "c", via: ann)
        XCTAssertNil(afterFlush, "the flush sent a newer one")
        await queue.enqueue(place("c", at: 60, updated: 10), via: ann)
        let newer = await queue.pendingPosition(forBook: "c", via: ann)
        XCTAssertEqual(newer, 60)
    }

    /// A sync still running at Delete All finishes later: its place must not come back (point 3).
    func testAPlaceMadeBeforeDeleteAllIsRefused() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let queue = queue([ann])
        let before = place("b", at: 30, updated: Int64(Date().timeIntervalSince1970 * 1000) - 1)
        await queue.deleteAll()
        await queue.enqueue(before, via: ann)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let after = place("c", at: 40, updated: Int64(Date().timeIntervalSince1970 * 1000) + 1)
        await queue.enqueue(after, via: ann)
        let left = await queue.snapshot()
        XCTAssertEqual(left.map(\.libraryItemId), ["c"])
    }

    /// Single sign-on with no user name, and no token that can be read: the place is still its
    /// account's, and no other account's (point 5).
    func testAnAccountWithNoKnownUserKeepsItsPlaces() async {
        let sso = AudiobookshelfAPI.queueTest(name: "", account: "sso-1")
        let other = AudiobookshelfAPI.queueTest(name: "", account: "sso-2")
        let queue = queue([sso, other])
        await queue.enqueue(place("b", at: 30), via: sso)
        let mine = await queue.pendingPosition(forBook: "b", via: sso)
        let theirs = await queue.pendingPosition(forBook: "b", via: other)
        XCTAssertEqual(mine, 30)
        XCTAssertNil(theirs)
        await queue.enqueue(place("b", at: 50, updated: 2), via: other)
        let still = await queue.pendingPosition(forBook: "b", via: sso)
        XCTAssertEqual(still, 30, "not merged with the other account's")
        await queue.flush(via: sso)
        XCTAssertEqual(sent.value, ["abs.example": [["b"]]])
    }

    /// The server is its host, port and path: typed in another case, or with its default port or
    /// a slash at the end, it is the same one; another port or path is another server (point 6).
    func testTheServerIsHostPortAndPath() async {
        XCTAssertEqual(ABSPlaceOwner.server(URL(string: "https://ABS.Example:443/")!), "abs.example")
        XCTAssertEqual(ABSPlaceOwner.server(URL(string: "http://abs.example:80/Books//")!), "abs.example/Books")
        XCTAssertEqual(ABSPlaceOwner.server(URL(string: "http://abs.example:13378")!), "abs.example:13378")
        XCTAssertEqual(ABSPlaceOwner.server(URL(string: "http://[fe80::1]:8080/abs/")!), "[fe80::1]:8080/abs")
        XCTAssertEqual(ABSPlaceOwner.server(URL(string: "https://abs.example./")!), "abs.example", "a dot at the end: the same host")
        XCTAssertEqual(ABSAccount(id: "a", host: URL(string: "https://ABS.example.")!).host, "abs.example")

        let typed = AudiobookshelfAPI.queueTest(host: "https://ABS.example:443/", name: "ann", userID: "user-ann")
        let same = AudiobookshelfAPI.queueTest(host: "https://abs.example", name: "ann", userID: "user-ann")
        let port = AudiobookshelfAPI.queueTest(host: "https://abs.example:8443", name: "ann", userID: "user-ann")
        let path = AudiobookshelfAPI.queueTest(host: "https://abs.example/other", name: "ann", userID: "user-ann")
        let queue = queue([typed])
        await queue.enqueue(place("b", at: 30), via: typed)
        have([same, port, path])  // added again
        let forSame = await queue.pendingPosition(forBook: "b", via: same)
        let forPort = await queue.pendingPosition(forBook: "b", via: port)
        let forPath = await queue.pendingPosition(forBook: "b", via: path)
        XCTAssertEqual(forSame, 30)
        XCTAssertNil(forPort, "another server on the same machine")
        XCTAssertNil(forPath, "another server behind the same host")
    }
}

// MARK: - beads_mobilemusic-piby: edited addresses, the same user on two accounts, a dot at the end

extension ABSPlaceOwnerTests {
    /// Android's `accountEdited` (beads_adagio-ousq): the account's places go to its new address,
    /// also one queued later by playback that started before the edit (beads_adagio-h0fp).
    func testAnAddressEditTakesThePlacesAlong() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "ann")
        let edited = AudiobookshelfAPI.queueTest(host: "https://abs.example/abs", name: "ann", userID: "user-ann", account: "ann")
        let queue = queue([ann])
        await queue.enqueue(place("b", at: 30), via: ann)
        have([edited])
        await queue.accountEdited(from: ann.placeOwner(), to: edited.placeOwner())

        let resumed = await queue.pendingPosition(forBook: "b", via: edited)
        XCTAssertEqual(resumed, 30)
        await queue.enqueue(place("c", at: 40), via: ann)  // still playing with the account as it was
        let later = await queue.pendingPosition(forBook: "c", via: edited)
        XCTAssertEqual(later, 40)
        await queue.flush(via: ann)
        XCTAssertEqual(sent.value, [:], "nothing is left for the old address")
        await queue.flush(via: edited)
        XCTAssertEqual(sent.value["abs.example"]?.flatMap { $0 }.sorted(), ["b", "c"])
        let left = await queue.isEmpty
        XCTAssertTrue(left)
    }

    /// Another user signed in with the edit: the places stay with the old address and user.
    func testAnEditToAnotherUserLeavesThePlaces() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "ann")
        let bob = AudiobookshelfAPI.queueTest(host: "https://abs.example/abs", name: "bob", userID: "user-bob", account: "ann")
        let queue = queue([ann])
        await queue.enqueue(place("b", at: 30), via: ann)
        let owner = await queue.snapshot().first?.owner
        have([bob])
        await queue.accountEdited(from: ann.placeOwner(), to: bob.placeOwner())
        let forBob = await queue.pendingPosition(forBook: "b", via: bob)
        XCTAssertNil(forBob)
        let kept = await queue.snapshot()
        XCTAssertEqual(kept.map(\.owner), [owner])
    }

    /// The same user's place from an account that is gone moves too; another stored account on the
    /// old address keeps its own (Android's `movedTo`).
    func testAnEditTakesAGoneAccountsPlacesOfTheSameUserOnly() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "ann")
        let gone = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "gone")
        let stays = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "stays")
        let edited = AudiobookshelfAPI.queueTest(host: "https://abs.example/abs", name: "ann", userID: "user-ann", account: "ann")
        let queue = queue([ann, gone, stays])
        await queue.enqueue(place("b", at: 30), via: gone)
        await queue.enqueue(place("c", at: 40), via: stays)
        have([edited, stays])
        await queue.accountEdited(from: ann.placeOwner(), to: edited.placeOwner())
        let b = await queue.pendingPosition(forBook: "b", via: edited)
        let c = await queue.pendingPosition(forBook: "c", via: edited)
        let cStays = await queue.pendingPosition(forBook: "c", via: stays)
        XCTAssertEqual(b, 30)
        XCTAssertNil(c, "the account still on the old address keeps it")
        XCTAssertEqual(cStays, 40)
    }

    /// What the old address took still stops an older place at the new one.
    func testAnEditKeepsWhatTheServerTook() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "ann")
        let edited = AudiobookshelfAPI.queueTest(host: "https://abs.example/abs", name: "ann", userID: "user-ann", account: "ann")
        let queue = queue([ann])
        await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "b"), before: Date(timeIntervalSince1970: 1), via: ann)  // 1000
        have([edited])
        await queue.accountEdited(from: ann.placeOwner(), to: edited.placeOwner())
        await queue.enqueue(place("b", at: 10, updated: 4), via: edited)
        let refused = await queue.pendingPosition(forBook: "b", via: edited)
        XCTAssertNil(refused)
    }

    /// An old place held back from the old address is held back from the new one (Android's `alsoMarkedFor`).
    func testAnEditKeepsAnOldPlaceHeldBack() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "ann")
        let edited = AudiobookshelfAPI.queueTest(host: "https://abs.example/abs", name: "ann", userID: "user-ann", account: "ann")
        let mark = ABSAccount(id: "ann", host: ann.host).mark(for: "old")
        let marked = #"[{"libraryItemId":"old","currentTime":1,"duration":1000,"progress":0.001,"isFinished":false,"lastUpdate":1,"notFor":["\#(mark)"]}]"#
        try Data(marked.utf8).write(to: file)
        let queue = queue([ann])
        have([edited])
        await queue.accountEdited(from: ann.placeOwner(), to: edited.placeOwner())
        let resumed = await queue.pendingPosition(forBook: "old", via: edited)
        XCTAssertNil(resumed)
        await queue.flush(via: edited)
        XCTAssertEqual(sent.value, [:])
    }

    /// A dot at the end of the host is the same host (Android's `server()`). A place queued before,
    /// with the dot in its owner hash, stays its account's, also once the dot is edited away.
    func testADotAtTheEndIsTheSameServer() async throws {
        let dotted = AudiobookshelfAPI.queueTest(host: "https://abs.example.", name: "ann", userID: "user-ann", account: "ann")
        let plain = AudiobookshelfAPI.queueTest(host: "https://abs.example", name: "ann", userID: "user-ann", account: "ann")
        let owner = await dotted.placeOwner()
        var stored = place("b", at: 30)
        stored.account = "ann"
        stored.owner = ABSPlaceOwner(account: "ann", server: "abs.example.", users: owner.users).key(for: "b")
        try JSONEncoder().encode([stored]).write(to: file)
        let queue = queue([plain])
        await queue.accountEdited(from: dotted.placeOwner(), to: plain.placeOwner())
        let resumed = await queue.pendingPosition(forBook: "b", via: plain)
        XCTAssertEqual(resumed, 30)
        let again = AudiobookshelfAPI.queueTest(host: "https://abs.example", name: "ann", userID: "user-ann", account: "again")
        await queue.enqueue(place("c", at: 40), via: dotted)
        have([again])
        let c = await queue.pendingPosition(forBook: "c", via: again)
        XCTAssertEqual(c, 40, "the same user on the same server, added again")
    }

    /// The same user with two accounts on one server: what one of them sent stops an older place of
    /// the other, and a flush sends the newest of both (Android's rule, beads_adagio-e9h7 point 5).
    func testTheSameUsersTwoAccountsNeverSetTheServerBack() async {
        let one = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "one")
        let two = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "two")
        let queue = queue([one, two])
        await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "b"), before: Date(timeIntervalSince1970: 1), via: one)  // 1000
        await queue.enqueue(place("b", at: 10, updated: 4), via: two)
        let refused = await queue.pendingPosition(forBook: "b", via: two)
        XCTAssertNil(refused, "the server has a newer one of that user")

        await queue.enqueue(place("c", at: 50, updated: 5000), via: one)
        await queue.enqueue(place("c", at: 20, updated: 4000), via: two)
        let newest = await queue.pendingPosition(forBook: "c", via: two)
        XCTAssertEqual(newest, 50)
        await queue.flush(via: two)
        XCTAssertEqual(sent.value, ["abs.example": [["c"]]])
        let left = await queue.isEmpty
        XCTAssertTrue(left, "the older one is out of date too")
        await queue.enqueue(place("c", at: 20, updated: 4500), via: one)
        let late = await queue.pendingPosition(forBook: "c", via: one)
        XCTAssertNil(late, "older than what the other account sent")
    }
    /// beads_mobilemusic-fj7w: an account edited to another user keeps its ID. What the new user's
    /// server took doesn't replace what the last user's took, which still stops the last user's
    /// older places.
    func testAnotherUsersSentPlaceKeepsTheLastUsersLimit() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "mine")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob", account: "mine")
        let queue = queue([ann])
        let key = ABSEpisodeProgressKey(libraryItemId: "b")
        await queue.removeOutdated(key, before: Date(timeIntervalSince1970: 2), via: ann)  // 2000
        have([bob])
        await queue.removeOutdated(key, before: Date(timeIntervalSince1970: 3), via: bob)  // 3000
        have([ann])
        await queue.enqueue(place("b", at: 10, updated: 1500), via: ann)
        let older = await queue.pendingPosition(forBook: "b", via: ann)
        XCTAssertNil(older, "ann's server has a newer one of hers")
    }
}

/// beads_mobilemusic-piby, Android beads_adagio-6ix4: the item playing is another account's when
/// its account differs, so its place is no resume point for this one.
@MainActor
final class LoadedPlaceAccountTests: XCTestCase {
    func testThePlayingItemsPlaceIsOnlyItsOwnAccounts() async {
        let service = AudioPlayerService.shared
        let mine = AudiobookshelfAPI.queueTest(account: "mine")
        let other = AudiobookshelfAPI.queueTest(account: "other")
        let file = AudiobookTimeline.File(index: 0, startOffset: 0, duration: 100, contentPath: "/nothing.mp3")
        let saved = (service.audiobookSession, service.audiobookTarget)
        defer { (service.audiobookSession, service.audiobookTarget) = saved }
        service.audiobookSession = AudiobookSession(
            book: Audiobook(id: "b", libraryItemId: "b", libraryId: "L", title: "Book", updatedAt: 0),
            sessionID: "", timeline: AudiobookTimeline(files: [file]), api: mine, startFile: file, startGlobalTime: 0, isOffline: true)
        service.audiobookTarget = .init(position: 42)
        let key = ABSEpisodeProgressKey(libraryItemId: "b")
        let place = await service.loadedPlace(of: key, via: mine)
        let others = await service.loadedPlace(of: key, via: other)
        XCTAssertEqual(place, 42)
        XCTAssertNil(others)
    }

    /// beads_mobilemusic-aaem: an account edited to another user keeps its ID, but the item playing
    /// is the last user's, so its place is no resume point for the new one. An address-only edit
    /// keeps the user, and the place.
    func testThePlayingItemsPlaceIsOnlyItsOwnUsers() async {
        let service = AudioPlayerService.shared
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "mine")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob", account: "mine")
        let moved = AudiobookshelfAPI.queueTest(host: "https://abs.example:8443", name: "ann", userID: "user-ann", account: "mine")
        let file = AudiobookTimeline.File(index: 0, startOffset: 0, duration: 100, contentPath: "/nothing.mp3")
        let saved = (service.audiobookSession, service.audiobookTarget)
        defer { (service.audiobookSession, service.audiobookTarget) = saved }
        service.audiobookSession = AudiobookSession(
            book: Audiobook(id: "b", libraryItemId: "b", libraryId: "L", title: "Book", updatedAt: 0),
            sessionID: "", timeline: AudiobookTimeline(files: [file]), api: ann, startFile: file, startGlobalTime: 0, isOffline: true)
        service.audiobookTarget = .init(position: 42)
        let key = ABSEpisodeProgressKey(libraryItemId: "b")
        let bobs = await service.loadedPlace(of: key, via: bob)
        let movedAnns = await service.loadedPlace(of: key, via: moved)
        XCTAssertNil(bobs, "edited to another user")
        XCTAssertEqual(movedAnns, 42, "the same user at a new address")
    }
}

extension ABSPlaceSalt {
    /// A fixed salt, through the `load` seam: the Keychain may not work on CI's simulator.
    static func useFixedForTests() {
        load = { Data(repeating: 7, count: 32) }
        forgetCached()
    }

    static func restoreForTests() {
        load = loadFromKeychain
        forgetCached()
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
    /// Each made-up account is another one, unless `account` says otherwise.
    static func queueTest(host: String = "https://abs.example", name: String = "ann", userID: String? = nil,
                          account: String? = nil) -> AudiobookshelfAPI {
        let url = URL(string: host)!
        let payload = userID.map { Data(#"{"userId":"\#($0)","type":"access"}"#.utf8).base64EncodedString() }
        let token = payload.map { "eyJhbGciOiJIUzI1NiJ9.\($0.replacingOccurrences(of: "=", with: "")).c2lnbmF0dXJl" } ?? "token"
        let auth = AudiobookshelfAuth(
            host: url, username: name, password: "p", providerID: account ?? "\(host) \(name) \(userID ?? "")", session: MockURLProtocolHandler.makeSession(),
            loadTokens: { _ in .init(accessToken: token, refreshToken: "r") }, saveTokens: { _, _ in }, clearTokens: { _ in }
        )
        return AudiobookshelfAPI(host: url, auth: auth)
    }
}

// MARK: - beads_mobilemusic-x28s: an item's places go out one at a time, the newest only

@MainActor
final class PlaceSendsTests: XCTestCase {
    private var log: [String] = []
    private var isOpen = false

    private func held(_ name: String) async {
        log.append(name)
        while !isOpen { try? await Task.sleep(nanoseconds: 1_000_000) }
        log.append("\(name) done")
    }

    private func waitFor(_ entry: String) async {
        for _ in 0..<500 where !log.contains(entry) { try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    func testAnItemsPlacesGoOutOneAtATimeTheNewestOnly() async {
        let sends = PlaceSends()
        sends.run("b") { _ in await self.held("1") }
        await waitFor("1")  // on its way
        sends.run("b") { _ in self.log.append("2") }
        let third = sends.run("b") { _ in self.log.append("3") }
        await sends.run("c") { _ in self.log.append("c") }.value
        XCTAssertEqual(log, ["1", "c"], "another item doesn't wait")
        isOpen = true
        await third.value
        XCTAssertEqual(log.filter { $0 != "c" }, ["1", "1 done", "3"], "2 is passed over")
    }

    func testTheLastPlaceGoesAtOnceAndAgainAfterAnOlderOne() async {
        let sends = PlaceSends()
        sends.run("b") { _ in await self.held("1") }
        await waitFor("1")  // on its way
        await sends.run("b", wait: false, again: { self.log.append("again") }) { outOfTurn in
            self.log.append(outOfTurn ? "last, out of turn" : "last")
        }.value
        XCTAssertEqual(log, ["1", "last, out of turn"])
        isOpen = true
        await waitFor("again")
        XCTAssertEqual(log, ["1", "last, out of turn", "1 done", "again"])
    }

    func testTheLastPlaceTakesAFreeTurn() async {
        let sends = PlaceSends()
        sends.run("b", wait: false, again: { self.log.append("again") }) { outOfTurn in
            await self.held(outOfTurn ? "last, out of turn" : "last")
        }
        let next = sends.run("b") { _ in self.log.append("next") }
        await waitFor("last")
        isOpen = true
        await next.value
        XCTAssertEqual(log, ["last", "last done", "next"], "sent even though a newer one was read, and that waits for it")
    }
    /// beads_mobilemusic-fj7w (Android's finding): the same item reopened after an edit to another
    /// user is another user's item. Ann's last place is sent again once her older one is done,
    /// also when bob's first place is read meanwhile; an address edit keeps the user, and the item.
    func testAnotherUsersPlaceOfTheSameItemDoesNotPassOverTheLastUsersOne() async {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "mine")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob", account: "mine")
        let moved = AudiobookshelfAPI.queueTest(host: "https://abs.example:8443", name: "ann", userID: "user-ann", account: "mine")
        let key = ABSEpisodeProgressKey(libraryItemId: "b")
        let anns = AudioPlayerService.placeSendsItem(key, via: ann, user: await ann.auth.users().first)
        let bobs = AudioPlayerService.placeSendsItem(key, via: bob, user: await bob.auth.users().first)
        XCTAssertNotEqual(anns, bobs)
        let moveds = AudioPlayerService.placeSendsItem(key, via: moved, user: await moved.auth.users().first)
        XCTAssertEqual(anns, moveds)

        let sends = PlaceSends()
        sends.run(anns) { _ in await self.held("ann 1") }
        await waitFor("ann 1")  // on its way
        sends.run(anns, wait: false, again: { self.log.append("ann again") }) { _ in self.log.append("ann last") }
        sends.run(bobs) { _ in self.log.append("bob 1") }
        isOpen = true
        await waitFor("ann again")
        XCTAssertTrue(log.contains("ann again"), "bob's place doesn't pass over ann's")
        XCTAssertTrue(log.contains("bob 1"))
    }
}

// MARK: - beads_mobilemusic-wt8l: Android's nvm4 - expiry, salted owner, lighter item check

final class ProgressQueueLeftoversTests: XCTestCase {
    private var file: URL!
    private let clock = NSLockedBox(Date(timeIntervalSince1970: 1_800_000_000))
    private let accounts = NSLockedBox<[ABSAccount]>([])
    /// Item IDs of each batch sent.
    private let sent = NSLockedBox<[[String]]>([])
    /// The item checks asked, as their URLs.
    private let asked = NSLockedBox<[URL]>([])
    /// The answer to an item check, by item; "b" and the like are there.
    private let items = NSLockedBox<[String: MockURLProtocolHandler.Response]>([:])
    private let me = NSLockedBox(MockURLProtocolHandler.Response(json: #"{"id":"u"}"#))
    private let batch = NSLockedBox(200)
    /// The server's progress, by item (404 when none), and the items it was asked for.
    private let progress = NSLockedBox<[String: MockURLProtocolHandler.Response]>([:])
    private let progressAsked = NSLockedBox<[String]>([])
    /// While true, each progress check waits for `release`.
    private let holdChecks = NSLockedBox(false)
    private let release = DispatchSemaphore(value: 0)
    private let day: Int64 = 24 * 60 * 60 * 1000
    private var nowMillis: Int64 { Int64(clock.value.timeIntervalSince1970 * 1000) }

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("abs-nvm4-\(UUID().uuidString).json")
        ABSPlaceSalt.useFixedForTests()
        MockURLProtocolHandler.reset()
        MockURLProtocolHandler.responder = { [sent, asked, items, me, batch, progress, progressAsked, holdChecks, release] request in
            let url = request.url!
            if url.path.hasSuffix("/api/me") { return me.value }
            if request.httpMethod == "GET", url.path.contains("/api/me/progress/") {
                progressAsked.update { $0.append(url.lastPathComponent) }
                if holdChecks.value { release.wait() }
                return progress.value[url.lastPathComponent] ?? .init(json: "{}", statusCode: 404)
            }
            if request.httpMethod == "GET" {
                asked.update { $0.append(url) }
                let item = url.lastPathComponent
                return items.value[item] ?? .init(json: #"{"id":"\#(item)"}"#)
            }
            let body = (try? JSONSerialization.jsonObject(with: Self.data(of: request)) as? [[String: Any]]) ?? []
            sent.update { $0.append(body.map { "\($0["libraryItemId"] ?? "")" }) }
            return .init(json: "{}", statusCode: batch.value)
        }
    }

    override func tearDown() {
        holdChecks.update { $0 = false }
        release.signal()
        MockURLProtocolHandler.reset()
        try? FileManager.default.removeItem(at: file)
        ABSPlaceSalt.restoreForTests()
    }

    private struct Locked: Error {}

    private nonisolated static func data(of request: URLRequest) -> Data {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
        }
        return data
    }

    private func queue() -> ABSProgressSyncQueue {
        ABSProgressSyncQueue(fileURL: file, accounts: { [accounts] in accounts.value }, now: { [clock] in clock.value })
    }

    /// The accounts on the phone are now these, each with whose places it takes.
    private func have(_ apis: [AudiobookshelfAPI]) async {
        var list: [ABSAccount] = []
        for api in apis { list.append(ABSAccount(id: api.auth.providerID, host: api.host, owner: await api.placeOwner())) }
        accounts.update { [list] in $0 = list }
    }

    private func place(_ item: String, at time: Double = 10, daysOld: Int64) -> ABSProgressUpdate {
        ABSProgressUpdate(libraryItemId: item, currentTime: time, duration: 1000, lastUpdate: nowMillis - daysOld * day)
    }

    /// Places from a version before 287, with no owner.
    private func storeOwnerless(_ places: [ABSProgressUpdate]) throws {
        try JSONEncoder().encode(places).write(to: file)
    }

    private func stored() throws -> [ABSProgressUpdate] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([ABSProgressUpdate].self, from: Data(contentsOf: file))
    }

    private static func unsalted(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 90-day expiry

    /// A place no account here may take goes once it is 90 days old; a younger one stays.
    func testAPlaceNoAccountTakesGoesAfter90Days() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")
        await have([ann, bob])
        let queue = queue()
        await queue.enqueue(place("old", daysOld: 91), via: ann)
        await queue.enqueue(place("young", daysOld: 89), via: ann)
        await have([bob])  // ann's account is gone

        let wasSent = await queue.flush(via: bob)
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value, [], "bob never gets ann's places")
        let left = await queue.snapshot().map(\.libraryItemId)
        XCTAssertEqual(left, ["young"])
    }

    /// While an account's user can't be told (no sign-in stored), its places may be its own: they stay.
    func testAnOldPlaceStaysWhileAnAccountsUserIsUnknown() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")
        await have([ann, bob])
        let queue = queue()
        await queue.enqueue(place("old", daysOld: 200), via: ann)
        accounts.update { $0 = $0.map { ABSAccount(id: $0.id, host: URL(string: "https://abs.example")!) } }

        await queue.flush(via: bob)
        let left = await queue.snapshot().map(\.libraryItemId)
        XCTAssertEqual(left, ["old"])
    }

    /// An old place for an item its server answers 403, 404 or 410 for (not there, or not this user's)
    /// can never be sent: it goes, as on Android. A young one stays.
    func testAnOldPlaceForAMissingItemGoes() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        try storeOwnerless([place("gone", daysOld: 91), place("young", daysOld: 10), place("forbidden", daysOld: 91),
                            place("removed", daysOld: 91), place("youngForbidden", daysOld: 10), place("b", daysOld: 1)])
        items.update { $0 = ["gone": .init(json: "{}", statusCode: 404), "young": .init(json: "{}", statusCode: 404),
                             "forbidden": .init(json: "{}", statusCode: 403), "removed": .init(json: "{}", statusCode: 410),
                             "youngForbidden": .init(json: "{}", statusCode: 403)] }
        let queue = queue()

        await queue.flush(via: ann)
        XCTAssertEqual(sent.value, [["b"]])
        let left = try stored().map(\.libraryItemId).sorted()
        XCTAssertEqual(left, ["young", "youngForbidden"])
    }

    /// Another 4xx says nothing of the item: the flush stops and nothing goes, as on Android.
    func testAnother4xxStopsTheFlush() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        try storeOwnerless([place("odd", daysOld: 91)])
        items.update { $0 = ["odd": .init(json: "{}", statusCode: 400)] }
        let queue = queue()
        await queue.enqueue(place("mine", daysOld: 1), via: ann)

        let wasSent = await queue.flush(via: ann)
        XCTAssertFalse(wasSent)
        XCTAssertEqual(sent.value, [])
        XCTAssertEqual(try stored().map(\.libraryItemId).sorted(), ["mine", "odd"])
    }

    /// A wrong address or a proxy answers 404 for everything: when no item is there and the server
    /// doesn't know the user either, no 404 is believed.
    func testA404FromSomethingElseDropsNothing() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        try storeOwnerless([place("gone", daysOld: 91)])
        items.update { $0 = ["gone": .init(json: "{}", statusCode: 404)] }
        me.update { $0 = .init(json: "{}", statusCode: 404) }
        let queue = queue()

        await queue.flush(via: ann)
        XCTAssertEqual(try stored().map(\.libraryItemId), ["gone"])
        me.update { $0 = .init(json: #"{"id":"u"}"#) }  // the right server, asked again
        await queue.flush(via: ann)
        XCTAssertEqual(try stored().map(\.libraryItemId), [])
    }

    // MARK: Lighter item check

    /// A 5xx says nothing of the item: the flush stops, also for the account's own places, and nothing goes.
    func testA5xxStopsTheFlush() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        try storeOwnerless([place("gone", daysOld: 91)])
        items.update { $0 = ["gone": .init(json: "{}", statusCode: 503)] }
        let queue = queue()
        await queue.enqueue(place("mine", daysOld: 1), via: ann)

        let wasSent = await queue.flush(via: ann)
        XCTAssertFalse(wasSent)
        XCTAssertEqual(sent.value, [])
        let left = await queue.snapshot().map(\.libraryItemId).sorted()
        XCTAssertEqual(left, ["gone", "mine"])
    }

    /// The check is not the expanded item, and only its ID is read: an item of an unusual shape is sent.
    func testAnItemOfAnyShapeIsThere() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        try storeOwnerless([place("odd", daysOld: 1)])
        items.update { $0 = ["odd": .init(json: #"{"id":"odd","media":5,"libraryId":[1]}"#)] }

        let wasSent = await queue().flush(via: ann)
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value, [["odd"]])
        XCTAssertEqual(asked.value.count, 1)
        XCTAssertNil(asked.value.first?.query, "not expanded")
    }

    /// A server that has an item is asked once a run.
    func testAnItemIsAskedForOnceARun() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        try storeOwnerless([place("b", daysOld: 1)])
        batch.update { $0 = 500 }
        let queue = queue()

        await queue.flush(via: ann)
        await queue.flush(via: ann)
        XCTAssertEqual(sent.value, [["b"], ["b"]])
        XCTAssertEqual(asked.value.count, 1)
    }

    // MARK: Salted owner

    /// The stored owner is no plain hash of the item, the server and the user, which a list of
    /// common names could be tested against.
    func testTheStoredOwnerIsSalted() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        await queue().enqueue(place("b", daysOld: 1), via: ann)
        let owner = try XCTUnwrap(try stored().first?.owner)
        XCTAssertNotEqual(owner, Self.unsalted("b abs.example id user-ann"))
        XCTAssertNotEqual(owner, Self.unsalted("b abs.example name ann"))
        XCTAssertFalse(owner.contains("user-ann"))
    }

    /// A place stored with the old plain hash is still its account's, and its account's flush stores
    /// it salted: none is lost.
    func testAnOldPlainOwnerIsSaltedAtTheNextFlush() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        var old = place("b", at: 30, daysOld: 1)
        old.account = ann.auth.providerID
        old.owner = Self.unsalted("b abs.example id user-ann")
        var byName = place("c", at: 40, daysOld: 1)
        byName.account = ann.auth.providerID
        byName.owner = Self.unsalted("c abs.example name ann")
        try JSONEncoder().encode([old, byName]).write(to: file)
        batch.update { $0 = 500 }
        let queue = queue()

        let resumed = await queue.pendingPosition(forBook: "b", via: ann)
        XCTAssertEqual(resumed, 30)
        await queue.flush(via: ann)
        let owners = try stored().compactMap(\.owner)
        XCTAssertEqual(owners.count, 2)
        XCTAssertFalse(owners.contains(old.owner!), "salted now")
        XCTAssertFalse(owners.contains(byName.owner!), "salted now")
        let again = await ABSProgressSyncQueue(fileURL: file, accounts: { [accounts] in accounts.value })
            .pendingPosition(forBook: "b", via: ann)
        XCTAssertEqual(again, 30, "still ann's")

        batch.update { $0 = 200 }
        await queue.flush(via: ann)
        XCTAssertEqual(sent.value.last?.sorted(), ["b", "c"])
        XCTAssertEqual(try stored(), [])
    }

    // MARK: Review round 2

    /// While the salt can't be read, an account's salted places are still its own, and nothing is
    /// dropped or re-keyed: whose a place is can't be told then.
    func testNothingIsDroppedOrRekeyedWithoutTheSalt() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")
        let noKey = AudiobookshelfAPI.queueTest(host: "http:abs", name: "carl", userID: "user-carl")  // no server key
        await have([ann, bob, noKey])
        let queue = queue()
        await queue.enqueue(place("a", at: 30, daysOld: 91), via: ann)
        var plain = place("p", at: 40, daysOld: 1)
        plain.account = ann.auth.providerID
        plain.owner = Self.unsalted("p abs.example id user-ann")
        await queue.enqueue(place("q", daysOld: 1), via: bob)
        // From ann's account that was removed and added again: hers by her user ID, which needs the salt.
        let removed = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann", account: "removed ann")
        await queue.enqueue(place("r", at: 50, daysOld: 91), via: removed)
        var places = await queue.snapshot()
        places.append(plain)
        try JSONEncoder().encode(places).write(to: file)
        let before = try stored()

        ABSPlaceSalt.load = { throw Locked() }
        ABSPlaceSalt.forgetCached()
        let reloaded = ABSProgressSyncQueue(fileURL: file, accounts: { [accounts] in accounts.value }, now: { [clock] in clock.value })
        let annsOwn = await reloaded.pendingPosition(forBook: "a", via: ann)
        XCTAssertEqual(annsOwn, 30, "still ann's")
        await reloaded.flush(via: noKey)
        await reloaded.flush(via: ann)
        XCTAssertEqual(try stored(), before, "nothing dropped or re-keyed")

        ABSPlaceSalt.useFixedForTests()  // readable again
        let afterwards = await reloaded.pendingPosition(forBook: "a", via: ann)
        XCTAssertEqual(afterwards, 30)
        let readded = await reloaded.pendingPosition(forBook: "r", via: ann)
        XCTAssertEqual(readded, 50, "the removed account's place is ann's again")
    }

    /// A salt read that failed before the first unlock is tried again at the unlock, not a minute later.
    func testTheUnlockReadsTheSaltAgain() {
        let loads = NSLockedBox(0)
        ABSPlaceSalt.load = {
            loads.update { $0 += 1 }
            throw Locked()
        }
        ABSPlaceSalt.forgetCached()
        XCTAssertNil(ABSPlaceSalt.value())
        XCTAssertNil(ABSPlaceSalt.value())
        XCTAssertEqual(loads.value, 1, "a failure stands")
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        _ = ABSPlaceSalt.value()
        XCTAssertEqual(loads.value, 2, "read again at the unlock")
    }

    /// An old place with no owner whose item this server answers 404 for stays while another account,
    /// whose user can't be told, may take it. On another host: on the same one it would not be ann's.
    func testAnOldMissingItemStaysWhileAnotherAccountMayTakeIt() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let other = AudiobookshelfAPI.queueTest(host: "https://other.example", name: "ann", userID: "user-ann")
        await have([ann])
        accounts.update { $0.append(ABSAccount(id: other.auth.providerID, host: other.host)) }
        try storeOwnerless([place("gone", daysOld: 91), place("b", daysOld: 1)])
        items.update { $0 = ["gone": .init(json: "{}", statusCode: 404)] }

        await queue().flush(via: ann)
        XCTAssertEqual(sent.value, [["b"]])
        XCTAssertEqual(try stored().map(\.libraryItemId), ["gone"])
    }

    /// Each stored account's old plain owners are salted, not only the flushing account's (Android's `rekey`).
    func testEveryAccountsPlainOwnersAreSalted() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        let bob = AudiobookshelfAPI.queueTest(name: "bob", userID: "user-bob")
        await have([ann, bob])
        var annsPlace = place("a", daysOld: 1)
        annsPlace.account = ann.auth.providerID
        annsPlace.owner = Self.unsalted("a abs.example id user-ann")
        var bobsPlace = place("b", daysOld: 1)
        bobsPlace.account = bob.auth.providerID
        bobsPlace.owner = Self.unsalted("b abs.example id user-bob")
        try JSONEncoder().encode([annsPlace, bobsPlace]).write(to: file)

        _ = await queue().pendingPosition(forBook: "a", via: ann)
        let owners = try stored().compactMap(\.owner)
        XCTAssertEqual(owners.count, 2)
        XCTAssertFalse(owners.contains(annsPlace.owner!))
        XCTAssertFalse(owners.contains(bobsPlace.owner!), "bob's too")
        let bobs = await queue().pendingPosition(forBook: "b", via: bob)
        XCTAssertEqual(bobs, 10)
    }

    /// Delete All My Data forgets the salt, in memory and in the Keychain.
    /// The Keychain part is checked only where the Keychain works: CI's simulator may have none.
    func testDeleteAllForgetsTheSalt() async throws {
        ABSPlaceSalt.load = { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }  // a new one at each read
        ABSPlaceSalt.forgetCached()
        let before = try XCTUnwrap(ABSPlaceSalt.value())
        try? KeychainService.save(before, for: ABSPlaceSalt.keychainKey, deviceOnly: true)
        await queue().deleteAll()
        XCTAssertNil(try? KeychainService.read(for: ABSPlaceSalt.keychainKey))
        XCTAssertNotEqual(ABSPlaceSalt.value(), before, "forgotten in memory too")
    }

    // MARK: beads_mobilemusic-7vac: a place from an earlier run goes only when the server has nothing newer

    /// The server's progress for an item, last updated at `lastUpdate`.
    private func serverHas(_ item: String, episode: String? = nil, at time: Double = 5, isFinished: Bool = false, lastUpdate: Int64) {
        var body: [String: Any] = ["libraryItemId": item, "currentTime": time, "isFinished": isFinished, "lastUpdate": lastUpdate]
        body["episodeId"] = episode
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        progress.update { $0[episode ?? item] = .init(json: json) }
    }

    /// A place left by an app that was killed, read now from the file: the server has newer progress from
    /// another device, so it is dropped, not sent (Android's beads_adagio-u5bp).
    func testAPlaceFromAnEarlierRunIsDroppedWhenTheServerIsNewer() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let left = place("b", daysOld: 2)
        await queue().enqueue(left, via: ann)
        serverHas("b", lastUpdate: left.lastUpdate + 1)

        let wasSent = await queue().flush(via: ann)  // a new run
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value, [], "never sets the server back")
        XCTAssertEqual(progressAsked.value, ["b"])
        XCTAssertEqual(try stored(), [], "dropped")
    }

    /// Not older (the same time), or no progress on the server at all (404): sent.
    func testAPlaceFromAnEarlierRunIsSentWhenTheServerIsNotNewer() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let same = place("same", daysOld: 2)
        let first = queue()
        await first.enqueue(same, via: ann)
        await first.enqueue(place("none", daysOld: 2), via: ann)
        serverHas("same", lastUpdate: same.lastUpdate)

        let wasSent = await queue().flush(via: ann)
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value.map { $0.sorted() }, [["none", "same"]])
        XCTAssertEqual(try stored(), [])
    }

    /// A check that fails says nothing of the server: the flush stops and every place stays.
    func testAFailedProgressCheckKeepsEveryPlace() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        await queue().enqueue(place("b", daysOld: 2), via: ann)

        for failure in [MockURLProtocolHandler.Response(json: "{}", statusCode: 503), .init(json: "{}", statusCode: -1),
                        .init(json: "<html>sign in</html>")] {
            progress.update { $0["b"] = failure }
            let wasSent = await queue().flush(via: ann)
            XCTAssertFalse(wasSent)
            XCTAssertEqual(sent.value, [])
            XCTAssertEqual(try stored().map(\.libraryItemId), ["b"])
        }
    }

    /// A place queued in this run is checked too (parity-4vw, beads_mobilemusic-nr6o): an app can stay
    /// suspended for days, so the server may have newer progress from another device by the time it goes.
    func testAPlaceQueuedThisRunIsDroppedWhenTheServerIsNewer() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let queue = queue()
        let now = place("b", daysOld: 0)
        await queue.enqueue(now, via: ann)
        serverHas("b", lastUpdate: now.lastUpdate + 1)

        let wasSent = await queue.flush(via: ann)  // the same run
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value, [], "never sets the server back")
        XCTAssertEqual(progressAsked.value, ["b"])
        XCTAssertEqual(try stored(), [], "dropped")
    }

    /// The server's progress is stamped later but is this app's own older sync that landed late (Android's
    /// kpl5): the newer place queued after it still goes. The sync's answer was lost (no `removeOutdated`):
    /// a live place is queued, and so counted as this app's, before its sync is sent.
    func testAPlaceIsSentWhenTheServersLaterProgressIsThisAppsOwn() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let queue = queue()
        let older = ABSProgressUpdate(libraryItemId: "b", currentTime: 20, duration: 1000, lastUpdate: nowMillis - 1000)
        await queue.enqueue(older, via: ann)  // a live sync: the server took it, the answer timed out
        let newer = place("b", at: 50, daysOld: 0)
        await queue.enqueue(newer, via: ann)
        serverHas("b", at: 20, lastUpdate: newer.lastUpdate + 5000)

        let wasSent = await queue.flush(via: ann)
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value, [["b"]])
        XCTAssertEqual(try stored(), [])
    }

    /// Marked finished on the web (beads_mobilemusic-tykh, parity-85g): the server keeps this app's own last
    /// position, 100, with isFinished and a later lastUpdate. The older place queued offline, 300, is dropped:
    /// sent, it would undo the finish. For a book and an episode alike.
    func testAFinishFromAnotherDeviceIsNotUndoneByAnOlderQueuedPlace() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let queue = queue()
        let synced = nowMillis - 3000
        for episode in [nil, "e1"] as [String?] {
            // Online at 100 (the server took it), then offline to 300.
            await queue.enqueue(ABSProgressUpdate(libraryItemId: "b", episodeId: episode, currentTime: 100, duration: 1000,
                                                  lastUpdate: synced), via: ann)
            await queue.enqueue(ABSProgressUpdate(libraryItemId: "b", episodeId: episode, currentTime: 300, duration: 1000,
                                                  lastUpdate: synced + 1000), via: ann)
            serverHas("b", episode: episode, at: 100, isFinished: true, lastUpdate: synced + 2000)
        }

        let wasSent = await queue.flush(via: ann)
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value, [], "the finish stays")
        XCTAssertEqual(try stored(), [], "dropped")
    }

    /// Started again on this device after it was finished elsewhere: the queued place is newer than the finish,
    /// so it is sent.
    func testAPlaceNewerThanAFinishIsSent() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let queue = queue()
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "b", currentTime: 40, duration: 1000, lastUpdate: nowMillis), via: ann)
        serverHas("b", at: 100, isFinished: true, lastUpdate: nowMillis - 5000)

        let wasSent = await queue.flush(via: ann)
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value, [["b"]])
        XCTAssertEqual(try stored(), [])
    }

    /// This app's own finish lands late, stamped by the server after the restart queued after it (kpl5): the
    /// finish is this app's, so the restart is still sent (Android's beads_adagio-4jo7).
    func testARestartAfterThisAppsOwnLateFinishIsSent() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let queue = queue()
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "b", currentTime: 995, duration: 1000, isFinished: true,
                                              lastUpdate: nowMillis - 2000), via: ann)  // a live sync, finished
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "b", currentTime: 5, duration: 1000, lastUpdate: nowMillis - 1000), via: ann)
        serverHas("b", at: 995, isFinished: true, lastUpdate: nowMillis + 3000)

        let wasSent = await queue.flush(via: ann)
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value, [["b"]])
        XCTAssertEqual(try stored(), [])
    }

    /// The same with a position that isn't a round number: it comes back from the server's JSON unchanged.
    func testAFractionalOwnPositionIsKnownAgain() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let queue = queue()
        await queue.enqueue(ABSProgressUpdate(libraryItemId: "b", currentTime: 1234.5678901234, duration: 2000,
                                              lastUpdate: nowMillis - 1000), via: ann)
        let newer = ABSProgressUpdate(libraryItemId: "b", currentTime: 1300, duration: 2000, lastUpdate: nowMillis)
        await queue.enqueue(newer, via: ann)
        serverHas("b", at: 1234.5678901234, lastUpdate: newer.lastUpdate + 5000)

        let wasSent = await queue.flush(via: ann)
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value, [["b"]])
    }

    /// A live sync of a newer place lands while the flush checks the server: the older queued place the flush
    /// read before is not sent after it.
    func testANewerPlaceTakenDuringTheCheckStopsTheOlderOne() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let queue = queue()
        await queue.enqueue(place("b", at: 150, daysOld: 1), via: ann)
        holdChecks.update { $0 = true }
        let flush = Task { await queue.flush(via: ann) }
        for _ in 0..<200 where progressAsked.value.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(progressAsked.value, ["b"], "the check is on its way")

        let live = place("b", at: 160, daysOld: 0)
        await queue.enqueue(live, via: ann)
        await queue.removeOutdated(ABSEpisodeProgressKey(libraryItemId: "b"),
                                   before: Date(timeIntervalSince1970: (Double(live.lastUpdate) + 1.5) / 1000), via: ann)
        holdChecks.update { $0 = false }
        release.signal()

        let wasSent = await flush.value
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value, [], "never sets the server back")
        XCTAssertEqual(try stored(), [], "the live one went, the older one is out of date")
    }

    /// Delete All forgets this app's own places: the server's progress at one of them counts as another device's.
    func testDeleteAllForgetsThisAppsOwnPlaces() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let queue = queue()
        await queue.enqueue(place("b", at: 20, daysOld: 0), via: ann)
        await queue.deleteAll()
        let newer = ABSProgressUpdate(libraryItemId: "b", currentTime: 50, duration: 1000, lastUpdate: nowMillis + 60_000)  // after the Delete All
        await queue.enqueue(newer, via: ann)
        serverHas("b", at: 20, lastUpdate: newer.lastUpdate + 5000)

        await queue.flush(via: ann)
        XCTAssertEqual(sent.value, [])
        XCTAssertEqual(try stored(), [], "dropped")
    }

    /// A place queued in this run that is newer than the server's still goes.
    func testAPlaceQueuedThisRunIsSentWhenTheServerIsOlder() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let queue = queue()
        let now = place("b", daysOld: 0)
        await queue.enqueue(now, via: ann)
        serverHas("b", lastUpdate: now.lastUpdate - 1)

        let wasSent = await queue.flush(via: ann)
        XCTAssertTrue(wasSent)
        XCTAssertEqual(sent.value, [["b"]])
        XCTAssertEqual(progressAsked.value, ["b"])
        XCTAssertEqual(try stored(), [])
    }

    // MARK: beads_mobilemusic-jkfw: an owned place's item is checked too

    /// An account's own place for an item it can no longer open (403) or that is gone (404) is held, not
    /// sent: the batch answers 200 for it anyway. If access comes back, it goes then.
    func testAnOwnedPlaceForAMissingItemIsHeld() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let queue = queue()
        await queue.enqueue(place("revoked", daysOld: 1), via: ann)
        await queue.enqueue(place("deleted", daysOld: 1), via: ann)
        items.update { $0 = ["revoked": .init(json: "{}", statusCode: 403), "deleted": .init(json: "{}", statusCode: 404)] }

        await queue.flush(via: ann)
        XCTAssertEqual(sent.value, [])
        XCTAssertEqual(try stored().map(\.libraryItemId).sorted(), ["deleted", "revoked"], "held")

        items.update { $0 = [:] }  // access is back
        clock.update { $0 += ABSProgressSyncQueue.askAgainAfter + 1 }
        await queue.flush(via: ann)
        XCTAssertEqual(sent.value.map { $0.sorted() }, [["deleted", "revoked"]])
    }

    /// An owned place whose item is still missing after 90 days can never be sent: it goes, as on Android.
    func testAnOldOwnedPlaceForAMissingItemGoes() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        let queue = queue()
        await queue.enqueue(place("gone", daysOld: 91), via: ann)
        await queue.enqueue(place("young", daysOld: 89), via: ann)
        items.update { $0 = ["gone": .init(json: "{}", statusCode: 404), "young": .init(json: "{}", statusCode: 404)] }

        await queue.flush(via: ann)
        XCTAssertEqual(sent.value, [])
        XCTAssertEqual(try stored().map(\.libraryItemId), ["young"])
    }

    /// No answer says nothing of the item: the flush stops and nothing goes.
    func testNoNetworkStopsTheFlush() async throws {
        let ann = AudiobookshelfAPI.queueTest(name: "ann", userID: "user-ann")
        await have([ann])
        try storeOwnerless([place("gone", daysOld: 91)])
        items.update { $0 = ["gone": .init(json: "{}", statusCode: -1)] }
        let queue = queue()
        await queue.enqueue(place("mine", daysOld: 1), via: ann)

        let wasSent = await queue.flush(via: ann)
        XCTAssertFalse(wasSent)
        XCTAssertEqual(sent.value, [])
        XCTAssertEqual(try stored().map(\.libraryItemId).sorted(), ["gone", "mine"])
    }
}
