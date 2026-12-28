// beads_mobilemusic-5md7 (parity-t38, Android #173): the Storage screen lists every
// account's downloads, each labelled with its account's name, and deletes one copy only.
#if os(iOS)
import XCTest
@testable import AdagioStream

@MainActor
final class StorageAccountLabelTests: XCTestCase {
    private let host = URL(string: "https://books.example.tv")!
    private lazy var home = Provider(id: UUID(), name: "Home", type: .audiobookshelf(host: host, username: "alice", password: "pw"))
    private lazy var work = Provider(id: UUID(), name: "Work", type: .audiobookshelf(host: host, username: "bob", password: "pw2"))

    private func label(_ accountID: String?, _ accounts: [Provider]?) -> String? {
        CarPlayTemplateManager.downloadAccountName(accountID, accounts: accounts)
    }

    func testEachCopyShowsItsAccountsName() {
        XCTAssertEqual(label(home.id.uuidString, [home, work]), "Home")
        XCTAssertEqual(label(work.id.uuidString, [home, work]), "Work")
    }

    func testARemovedAccountSaysSo() {
        XCTAssertEqual(label("gone", [home]), "Removed account")
        XCTAssertEqual(label("gone", []), "Removed account")
    }

    func testUnreadAccountsAndOwnerlessCopiesShowNoLabel() {
        XCTAssertNil(label(home.id.uuidString, nil))
        XCTAssertNil(label("gone", nil))
        XCTAssertNil(label(nil, [home]))
    }

    func testNeverShowsALoginOrHost() {
        let names = ["alice", "pw", "books.example.tv", "alice@books", "", "https://x"]
        let accounts = names.map { Provider(id: UUID(), name: $0, type: home.type) }
        for account in accounts {
            XCTAssertEqual(label(account.id.uuidString, accounts), "Audiobookshelf", account.name)
        }
    }

    func testSubtitlePutsTheAccountFirst() {
        XCTAssertEqual(CarPlayTemplateManager.storageSubtitle("Author", account: "Home"), "Home · Author")
        XCTAssertEqual(CarPlayTemplateManager.storageSubtitle(nil, account: "Home"), "Home")
        XCTAssertEqual(CarPlayTemplateManager.storageSubtitle("", account: "Home"), "Home")
        XCTAssertEqual(CarPlayTemplateManager.storageSubtitle("Author", account: nil), "Author")
        XCTAssertNil(CarPlayTemplateManager.storageSubtitle(nil, account: nil))
    }

    // MARK: - The listing and the delete

    private var made: [(String, String)] = []

    override func tearDown() async throws {
        for (id, owner) in made {
            if let dir = DownloadManager.bookDirectoryURL(bookID: id, accountID: owner) { try? FileManager.default.removeItem(at: dir) }
        }
    }

    private func save(_ id: String, owner: String, in store: NavidromeStore) throws -> String {
        let path = try XCTUnwrap(DownloadManager.bookFilePath(bookID: id, accountID: owner, ino: "ino"))
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: URL(fileURLWithPath: path))
        made.append((id, owner))
        try store.upsert(audiobookDownload: AudiobookDownloadRecord(
            id: id, title: "Book", status: .completed,
            files: [AudiobookDownloadFile(index: 0, ino: "ino", startOffset: 0, duration: 10,
                                          localPath: DownloadManager.storedPath(for: URL(fileURLWithPath: path)))],
            chapters: [], createdAt: 1, updatedAt: 2, accountID: owner
        ))
        return path
    }

    func testEveryAccountsCopyIsListedAndDeletingOneKeepsTheOther() throws {
        let store = try makeInMemoryNavidromeStore()
        let manager = DownloadManager(store: store)
        let homeFile = try save("li_1", owner: home.id.uuidString, in: store)
        let workFile = try save("li_1", owner: work.id.uuidString, in: store)
        manager.refreshAudiobookDownloads()

        let listed = manager.audiobookDownloads
        XCTAssertEqual(Set(listed.compactMap(\.accountID)), [home.id.uuidString, work.id.uuidString])
        XCTAssertEqual(Set(listed.map { label($0.accountID, [home, work]) }), ["Home", "Work"])

        manager.deleteDownload(try XCTUnwrap(listed.first { $0.accountID == home.id.uuidString }))

        XCTAssertEqual(manager.audiobookDownloads.map(\.accountID), [work.id.uuidString])
        XCTAssertFalse(FileManager.default.fileExists(atPath: homeFile))
        XCTAssertTrue(FileManager.default.fileExists(atPath: workFile))
    }
}
#endif
