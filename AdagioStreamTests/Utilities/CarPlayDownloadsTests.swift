// beads_mobilemusic-pat9 (parity-3c0, Android #182): the CarPlay Downloads list.
#if os(iOS)
import Combine
import XCTest
@testable import AdagioStream

@MainActor
final class CarPlayDownloadsTests: XCTestCase {
    private let home = Provider(
        id: UUID(), name: "Home",
        type: .audiobookshelf(host: URL(string: "http://abs.example")!, username: "bob", password: "pw")
    )

    private func record(_ id: String, account: String?, status: DownloadStatus = .completed, author: String? = "Author", currentTime: Double? = nil) -> AudiobookDownloadRecord {
        AudiobookDownloadRecord(
            id: id, title: "Title \(id)", author: author, status: status,
            files: [], chapters: [], createdAt: 0, updatedAt: 0, currentTime: currentTime, accountID: account
        )
    }

    func testRowsListBooksAndEpisodesWithTheAccountFirst() {
        let account = home.id.uuidString
        let episode = AudiobookDownloadRecord.episodeRecordID(showID: "show", episodeID: "ep")
        let rows = CarPlayTemplateManager.carDownloadRows(
            [record("b1", account: account), record(episode, account: account, author: "The Show")],
            accounts: [home]
        )
        XCTAssertEqual(rows.map(\.recordID), ["b1", episode])
        XCTAssertEqual(rows.map(\.detail), ["Home · Author", "Home · The Show"])
        XCTAssertEqual(rows.map(\.accountRemoved), [false, false])
    }

    func testOnlyFinishedDownloadsWithAnAccountAreListed() {
        let account = home.id.uuidString
        let rows = CarPlayTemplateManager.carDownloadRows(
            [record("done", account: account), record("going", account: account, status: .downloading),
             record("failed", account: account, status: .failed), record("ownerless", account: nil)],
            accounts: [home]
        )
        XCTAssertEqual(rows.map(\.recordID), ["done"])
    }

    func testARemovedAccountsDownloadSaysSoAndNoRowShowsALogin() {
        let named = Provider(id: home.id, name: "bob", type: home.type)
        let rows = CarPlayTemplateManager.carDownloadRows(
            [record("b1", account: home.id.uuidString), record("b2", account: "gone", author: nil)],
            accounts: [named]
        )
        XCTAssertEqual(rows.map(\.detail), ["Audiobookshelf · Author", "Removed account"])
        XCTAssertEqual(rows.map(\.accountRemoved), [false, true])
    }

    /// Before the accounts are read, nobody is called removed.
    func testUnknownAccountsLabelNoOne() {
        let rows = CarPlayTemplateManager.carDownloadRows([record("b1", account: "gone", author: nil)], accounts: nil)
        XCTAssertEqual(rows.map(\.detail), [nil])
        XCTAssertEqual(rows.map(\.accountRemoved), [false])
    }

    /// The place of a playing download is saved every ~20 s: that must not reload the car's list.
    func testASavedPlaceDoesNotRefreshTheList() {
        let account = home.id.uuidString
        let records = CurrentValueSubject<[AudiobookDownloadRecord], Never>([record("b1", account: account)])
        var emitted = 0
        let c = CarPlayTemplateManager.carDownloadRowsPipeline(records, accounts: Just([home]))
            .sink { _ in emitted += 1 }
        records.send([record("b1", account: account, currentTime: 20)])
        records.send([record("b1", account: account, currentTime: 40)])
        XCTAssertEqual(emitted, 1)
        records.send([record("b1", account: account), record("b2", account: account)])
        XCTAssertEqual(emitted, 2)
        c.cancel()
    }

    func testPlaybackUsesTheRowsOwnAccount() {
        let other = Provider(id: UUID(), name: "Work", type: .audiobookshelf(host: URL(string: "http://work.example")!, username: "w", password: "p"))
        let manager = ProviderManager(automaticallyLoad: false)
        manager.providers = [home, other]
        XCTAssertEqual(manager.audiobookshelfAPI(accountID: other.id.uuidString)?.auth.providerID, other.id.uuidString)
        XCTAssertNil(manager.audiobookshelfAPI(accountID: "gone"))
    }
}
#endif
