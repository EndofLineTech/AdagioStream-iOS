// beads_mobilemusic-pat9 (parity-3c0, Android #182): the CarPlay Downloads list.
#if os(iOS)
import CarPlay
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
    }

    /// Before the accounts are read, nobody is called removed.
    func testUnknownAccountsLabelNoOne() {
        let rows = CarPlayTemplateManager.carDownloadRows([record("b1", account: "gone", author: nil)], accounts: nil)
        XCTAssertEqual(rows.map(\.detail), [nil])
    }

    /// As Android's storage label: the author still follows a removed account.
    func testARemovedAccountKeepsTheAuthor() {
        let rows = CarPlayTemplateManager.carDownloadRows([record("b1", account: "gone")], accounts: [home])
        XCTAssertEqual(rows.map(\.detail), ["Removed account · Author"])
    }

    /// Android's `exportedAccountName`: a name that is, holds or is part of the address never shows.
    func testANameFromTheAddressShowsTheDefault() {
        let host = URL(string: "https://abs.example.com/shelf?lib=books")!
        for name in ["example.com", "Example", "10.0.0.5", "abs.example.com:443", "shelf", "My books", "  "] {
            let provider = Provider(name: name, type: .audiobookshelf(host: host, username: "bob", password: "pw"))
            XCTAssertEqual(CarPlayTemplateManager.downloadAccountLabel(provider), "Audiobookshelf", name)
        }
        let decoded = Provider(name: "café", type: .audiobookshelf(host: URL(string: "https://abs.example.com/caf%C3%A9")!, username: "", password: ""))
        XCTAssertEqual(CarPlayTemplateManager.downloadAccountLabel(decoded), "Audiobookshelf")
        XCTAssertEqual(CarPlayTemplateManager.downloadAccountLabel(home), "Home")
    }

    func testTheRootShowsDownloadsOnlyWhenSomethingIsListed() {
        XCTAssertFalse(CarPlayTemplateManager.rootShowsDownloads([]))
        let rows = CarPlayTemplateManager.carDownloadRows([record("b1", account: home.id.uuidString)], accounts: [home])
        XCTAssertTrue(CarPlayTemplateManager.rootShowsDownloads(rows))
    }

    /// No account (removed, or not read yet): the tap says so, never nothing (Android's `tellCarAccountGone`).
    /// With one, the play funnel decides, offline copy included ("This audiobook isn't downloaded…").
    func testATapWithNoAccountSaysItWasRemoved() {
        XCTAssertEqual(CarPlayTemplateManager.downloadTapRefusal(hasAccount: false), "This account was removed.")
        XCTAssertNil(CarPlayTemplateManager.downloadTapRefusal(hasAccount: true))
    }

    /// A book or episode row tapped after its account was removed says so, as Android #171 (beads_mobilemusic-zw8l).
    func testATappedRowWhoseAccountWasRemovedPlaysNothing() async throws {
        let providers = ProviderManager(
            automaticallyLoad: false,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: .inMemory()
        )
        providers.providers = [home]
        let type: NSObject.Type = CPInterfaceController.self
        let controller: CPInterfaceController = try XCTUnwrap(type.init() as? CPInterfaceController)
        let manager = CarPlayTemplateManager(interfaceController: controller, audioPlayer: .shared, providerManager: providers)
        var alerts: [String] = []
        manager.carAlertHook = { alerts.append($0) }
        let listedWith = try XCTUnwrap(providers.audiobookshelfAPI)
        XCTAssertNotNil(manager.tapAccount(of: listedWith))
        XCTAssertEqual(alerts, [])
        providers.providers = []
        XCTAssertNil(manager.tapAccount(of: listedWith))
        XCTAssertEqual(alerts, ["This account was removed."])
    }

    private func label(_ name: String, _ host: String, user: String = "bob") -> String {
        CarPlayTemplateManager.downloadAccountLabel(
            Provider(name: name, type: .audiobookshelf(host: URL(string: host)!, username: user, password: "pw")))
    }

    func testANameHoldingTheLoginOrAnAddressShapeShowsTheDefault() {
        XCTAssertEqual(label("bob's shelf", "https://abs.example.com"), "Audiobookshelf")
        XCTAssertEqual(label("my://shelf", "https://abs.example.com"), "Audiobookshelf")
        XCTAssertEqual(label("me@home", "https://abs.example.com"), "Audiobookshelf")
    }

    /// Only the host is checked for holding the name (bead ss6w on Android): a path or query word is no host.
    func testAnOrdinaryNameShowsBesideAPath() {
        XCTAssertEqual(label("Car", "https://abs.example.com/library"), "Car")
        XCTAssertEqual(label("Books", "https://x.com/audiobookshelf"), "Books")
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
