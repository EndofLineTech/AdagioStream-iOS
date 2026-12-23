import XCTest
import GRDB
@testable import AdagioStream

// beads_mobilemusic-du1o (Android beads_adagio-m4no): rows saved before owners
// are no account's, so nobody can play them offline. With exactly one
// Audiobookshelf account, on or off, it gets them; with none or two or more,
// nothing changes. Only the owner changes: files, place and status stay, and
// an account's own copy of the same item is never touched.
@MainActor
final class OwnerlessDownloadsTests: XCTestCase {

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

    /// A one-file row of `owner`, its file on disk in that owner's folder (`Downloads/abs/<id>/` for no owner).
    @discardableResult
    private func save(_ id: String, owner: String?, title: String = "Book", status: DownloadStatus = .completed,
                      currentTime: Double? = nil) throws -> String {
        let path = try XCTUnwrap(DownloadManager.bookFilePath(bookID: id, accountID: owner, ino: "ino"))
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: URL(fileURLWithPath: path))
        made.append((id, owner))
        try store.upsert(audiobookDownload: AudiobookDownloadRecord(
            id: id, title: title, status: status,
            files: [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 10,
                                          localPath: DownloadManager.storedPath(for: URL(fileURLWithPath: path)))],
            chapters: [], createdAt: 1, updatedAt: 2, currentTime: currentTime, accountID: owner
        ))
        manager.refreshAudiobookDownloads()
        return path
    }

    // MARK: Store

    func testGivesEveryOwnerlessRowAsItIs() throws {
        try save("li_1", owner: nil, status: .completed, currentTime: 42)
        try save("li_2", owner: nil, status: .failed)
        try save("li_3", owner: "account-b")
        let before = try XCTUnwrap(store.audiobookDownload(forBook: "li_1", accountID: nil))

        let result = try store.giveOwnerlessAudiobookDownloads(to: "account-a")

        XCTAssertEqual(result.given, 2)
        XCTAssertEqual(result.kept, 0)
        var given = try XCTUnwrap(store.audiobookDownload(forBook: "li_1", accountID: "account-a"))
        XCTAssertEqual(given.accountID, "account-a")
        given.accountID = nil
        XCTAssertEqual(given, before, "only the owner changes: files, place, status, times")
        XCTAssertEqual(try store.audiobookDownload(forBook: "li_2", accountID: "account-a")?.status, .failed)
        XCTAssertNotNil(try store.audiobookDownload(forBook: "li_3", accountID: "account-b"), "another account's row stays")
        XCTAssertTrue(try store.allAudiobookDownloads().allSatisfy { $0.accountID != nil })
    }

    func testAccountsOwnCopyIsKeptAndTheOwnerlessOneStaysApart() throws {
        try save("li_1", owner: "account-a", title: "mine")
        let oldPath = try save("li_1", owner: nil, title: "old")
        let mine = try XCTUnwrap(store.audiobookDownload(forBook: "li_1", accountID: "account-a"))

        let result = try store.giveOwnerlessAudiobookDownloads(to: "account-a")

        XCTAssertEqual(result.given, 0)
        XCTAssertEqual(result.kept, 1)
        XCTAssertEqual(try store.audiobookDownload(forBook: "li_1", accountID: "account-a"), mine, "never overwritten")
        XCTAssertEqual(try store.audiobookDownload(forBook: "li_1", accountID: nil)?.title, "old", "never merged or dropped")
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldPath))
    }

    func testSecondRunGivesNothingMore() throws {
        try save("li_1", owner: nil)
        _ = try store.giveOwnerlessAudiobookDownloads(to: "account-a")
        let rows = try store.allAudiobookDownloads()

        let again = try store.giveOwnerlessAudiobookDownloads(to: "account-a")

        XCTAssertEqual(again.given, 0)
        XCTAssertEqual(again.kept, 0)
        XCTAssertEqual(try store.allAudiobookDownloads(), rows)
    }

    // MARK: Files of a given row (they stay in Downloads/abs/<id>/)

    func testGivenRowPlaysOfflineFromItsOldFolder() throws {
        let oldPath = try save("li_1", owner: nil)
        manager.giveOwnerlessDownloads(to: "account-a")

        let book = try XCTUnwrap(manager.downloadedBook(itemID: "li_1", accountID: "account-a"))
        XCTAssertEqual(book.timeline().files.first?.contentPath, oldPath)
        XCTAssertNotNil(manager.downloadRecord(id: "li_1", accountID: "account-a"), "the published list has the new owner")
    }

    func testRemovingAGivenRowRemovesItsFilesInTheOldFolderOnly() throws {
        let given = try save("li_1", owner: nil)
        let other = try save("li_2", owner: nil)
        manager.giveOwnerlessDownloads(to: "account-a")

        manager.deleteBookDownload(itemID: "li_1", accountID: "account-a")

        XCTAssertFalse(FileManager.default.fileExists(atPath: given))
        let oldFolder = try XCTUnwrap(DownloadManager.bookDirectoryURL(bookID: "li_1", accountID: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFolder.path), "the emptied old folder goes")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other))
        XCTAssertNotNil(try store.audiobookDownload(forBook: "li_2", accountID: "account-a"))
    }

    func testRetryingAGivenFailedRowLeavesNoOldFileBehind() throws {
        let oldPath = try save("li_1", owner: nil, status: .failed)
        manager.giveOwnerlessDownloads(to: "account-a")
        let host = try XCTUnwrap(URL(string: "https://abs.example.test"))
        let auth = AudiobookshelfAuth(host: host, username: "listener", password: "pw", providerID: "account-a",
                                      loadTokens: { _ in nil }, saveTokens: { _, _ in }, clearTokens: { _ in })
        made.append(("li_1", "account-a"))

        manager.downloadBook(itemID: "li_1", title: "Book", author: nil, coverPath: nil, duration: 10,
                             files: [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 10)],
                             chapters: [], via: AudiobookshelfAPI(host: host, auth: auth))

        XCTAssertFalse(FileManager.default.fileExists(atPath: oldPath), "fetched again, so the old copy can't linger unlisted")
        let oldFolder = try XCTUnwrap(DownloadManager.bookDirectoryURL(bookID: "li_1", accountID: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFolder.path), "the emptied old folder goes")
        let row = try XCTUnwrap(store.audiobookDownload(forBook: "li_1", accountID: "account-a"))
        XCTAssertEqual(row.status, .downloading)
        XCTAssertNil(row.files.first?.localPath)
    }

    // MARK: When it runs (ProviderManager)

    private func abs(_ name: String, enabled: Bool = true) -> Provider {
        Provider(name: name, type: .audiobookshelf(host: URL(string: "https://abs.example.test")!, username: "u", password: "p"),
                 isEnabled: enabled)
    }

    private func providerManager(with accounts: [Provider], readable: Bool = true,
                                 unknown: [Any] = []) throws -> (ProviderManager, () -> [String]) {
        let known = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(accounts)) as? [Any])
        var stored: Data? = try JSONSerialization.data(withJSONObject: known + unknown)
        let accountStore = ProviderStore(read: {
            guard readable else { throw KeychainService.KeychainError.readFailed(-25308) }
            return stored
        }, save: { stored = $0 })
        let pm = ProviderManager(
            automaticallyLoad: false, settingsFilename: "ownerless-\(UUID().uuidString).json",
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: accountStore
        )
        pm.audiobookshelfAuthMaker = { p in
            AudiobookshelfAuth(host: URL(string: "https://abs.example.test")!, username: "u", password: "p",
                               providerID: p.id.uuidString, loadTokens: { _ in nil }, saveTokens: { _, _ in }, clearTokens: { _ in })
        }
        var given: [String] = []
        pm.giveOwnerlessDownloads = { given.append($0) }
        return (pm, { given })
    }

    func testTheOnlyABSAccountGetsThemAtLaunchEvenWhenOff() async throws {
        let only = abs("Books", enabled: false)
        let music = Provider(name: "Music", type: .subsonic(host: URL(string: "https://nd.example.test")!, username: "u", password: "p"))
        let (pm, given) = try providerManager(with: [only, music])
        await pm.loadProviders()
        XCTAssertEqual(given(), [only.id.uuidString])
    }

    func testNoneOrTwoABSAccountsGiveNothing() async throws {
        let music = Provider(name: "Music", type: .subsonic(host: URL(string: "https://nd.example.test")!, username: "u", password: "p"))
        for accounts in [[music], [abs("A"), abs("B")]] {
            let (pm, given) = try providerManager(with: accounts)
            await pm.loadProviders()
            XCTAssertEqual(given(), [])
        }
    }

    func testAnAccountThisBuildCantReadGivesNothing() async throws {
        // It might be a second ABS account; Android reads all accounts or none.
        let (pm, given) = try providerManager(with: [abs("A")], unknown: [["name": "Future"]])
        await pm.loadProviders()
        XCTAssertEqual(pm.providers.count, 1)
        XCTAssertEqual(given(), [])
    }

    func testUnreadableAccountsGiveNothing() async throws {
        let (pm, given) = try providerManager(with: [abs("A")], readable: false)
        await pm.loadProviders()
        XCTAssertEqual(given(), [])
    }

    func testAnAccountChangeLeavingOneABSAccountGivesThemToIt() async throws {
        let a = abs("A"), b = abs("B")
        let (pm, given) = try providerManager(with: [a, b])
        await pm.loadProviders()
        XCTAssertEqual(given(), [])

        let deleted = await pm.deleteProvider(b)

        XCTAssertTrue(deleted)
        XCTAssertEqual(given(), [a.id.uuidString])
    }
}
