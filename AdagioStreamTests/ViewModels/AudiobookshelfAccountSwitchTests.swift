import XCTest
@testable import AdagioStream

// beads_mobilemusic-5eth — the Library's ABS view model follows the active
// account: kept (no reload) while the account is the same, replaced by a fresh,
// unloaded one after a switch, and gone when no ABS account is on.
@MainActor
final class AudiobookshelfAccountSwitchTests: XCTestCase {

    private func api(_ accountID: String) -> AudiobookshelfAPI {
        let host = URL(string: "https://abs.example.test")!
        return AudiobookshelfAPI(host: host, auth: AudiobookshelfAuth(host: host, username: "u", password: "p", providerID: accountID))
    }

    func testSameAccountKeepsTheLoadedViewModel() {
        let current = AudiobookshelfLibraryViewModel(api: api("A"))
        XCTAssertTrue(AudiobookshelfLibraryViewModel.forAccount(of: api("A"), current: current) === current)
    }

    func testSwitchGivesAFreshViewModelForTheNewAccount() {
        let current = AudiobookshelfLibraryViewModel(api: api("A"))
        let switched = AudiobookshelfLibraryViewModel.forAccount(of: api("B"), current: current)
        XCTAssertFalse(switched === current)
        XCTAssertEqual(switched?.accountID, "B")
        XCTAssertEqual(switched?.booksState, .idle)   // loading spinner, no old rows
        XCTAssertEqual(switched?.books.isEmpty, true)

        let back = AudiobookshelfLibraryViewModel.forAccount(of: api("A"), current: switched)
        XCTAssertEqual(back?.accountID, "A")
        XCTAssertFalse(back === switched)
    }

    /// The Library's task id: the same account `audiobookshelfAPI` picks, read without building a client.
    func testAccountIDIsTheActiveABSAccount() {
        let host = URL(string: "https://abs.example.test")!
        let off = Provider(name: "Off", type: .audiobookshelf(host: host, username: "o", password: "p"), isEnabled: false)
        let music = Provider(name: "Music", type: .subsonic(host: host, username: "m", password: "p"))
        let home = Provider(name: "Home", type: .audiobookshelf(host: host, username: "h", password: "p"))
        let manager = ProviderManager(automaticallyLoad: false)
        XCTAssertNil(manager.audiobookshelfAccountID)
        manager.providers = [off, music, home]
        XCTAssertEqual(manager.audiobookshelfAccountID, home.id.uuidString)
        XCTAssertEqual(manager.audiobookshelfAccountID, manager.audiobookshelfAPI?.auth.providerID)
    }

    func testFirstAccountAndNoAccount() {
        XCTAssertEqual(AudiobookshelfLibraryViewModel.forAccount(of: api("A"), current: nil)?.accountID, "A")
        XCTAssertNil(AudiobookshelfLibraryViewModel.forAccount(of: nil, current: AudiobookshelfLibraryViewModel(api: api("A"))))
    }
}
