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

    func testFirstAccountAndNoAccount() {
        XCTAssertEqual(AudiobookshelfLibraryViewModel.forAccount(of: api("A"), current: nil)?.accountID, "A")
        XCTAssertNil(AudiobookshelfLibraryViewModel.forAccount(of: nil, current: AudiobookshelfLibraryViewModel(api: api("A"))))
    }
}
