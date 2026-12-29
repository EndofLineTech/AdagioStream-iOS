import XCTest
@testable import AdagioStream

/// beads_mobilemusic-vlhf: deleting an Audiobookshelf account deletes its downloads, so the
/// confirmation says so (Android's `deleteAccountMessage`).
final class AccountDeleteMessageTests: XCTestCase {
    private func message(_ type: Provider.ProviderType) -> String {
        ProviderManagementView.deleteConfirmationMessage(for: Provider(name: "Books", type: type))
    }

    func testAudiobookshelfSaysItsDownloadsGoToo() throws {
        let host = try XCTUnwrap(URL(string: "https://abs.example"))
        XCTAssertEqual(message(.audiobookshelf(host: host, username: "u", password: "p")),
                       "Are you sure you want to delete \"Books\"? You'll lose access to its Audiobookshelf library. "
                       + "Its downloaded audiobooks and podcast episodes will also be removed from this device.")
    }

    func testOtherAccountsSayNothingOfDownloads() throws {
        let url = try XCTUnwrap(URL(string: "https://tv.example/list.m3u"))
        XCTAssertFalse(message(.m3u(url: url, epgURL: nil)).contains("download"))
    }
}
