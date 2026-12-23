@testable import AdagioStream
import XCTest

/// Builds before lv2d could save a shared stream with its whole address, login included, as its name
/// (beads_mobilemusic-j43s). Loading renames those entries the way a share names one now, and only them.
@MainActor
final class CustomPlaylistLoginNameTests: XCTestCase {
    private struct SaveFailed: Error {}

    private func entry(_ name: String, _ address: String, channel: String? = nil) -> CustomPlaylistEntry {
        CustomPlaylistEntry(name: name, streamURL: URL(string: address)!,
                            logoURL: URL(string: "https://example.com/logo.png"), sourceChannelID: channel)
    }

    /// One playlist of two groups: leaked names among names the user chose.
    private func stored() -> [CustomPlaylist] {
        let shared = CustomPlaylistGroup(name: "Shared", entries: [
            entry("http://user:pass@example.com/live/1.ts", "http://user:pass@example.com/live/1.ts"),
            entry("Kitchen Radio", "http://user:pass@example.com/live/2.ts"),
            entry("http:///live/user/pass/1.ts", "http:///live/user/pass/1.ts"),
            entry("Radio pass", "http://user:pass@example.com/3.ts"),
            entry("My USER:PASS@example.com", "http://user:pass@example.com/4.ts"),
            entry("user@example.com", "http://user@example.com/5.ts"),
        ])
        let channels = CustomPlaylistGroup(name: "Channels", entries: [
            entry("BBC One", "http://example.com/live/user/pass/4.ts", channel: "c4"),
            entry("ESPN @ Night", "http://a:secret@example.com/x", channel: "c5"),
            entry("Kitchen Radio", "http://a:secret@example.com/x"),
            entry("example.com/live/user/pass/5.ts", "http://example.com/live/user/pass/5.ts"),
            entry("", "http://user:pass@example.com/6.ts"),
        ])
        return [CustomPlaylist(name: "Mine", groups: [shared, channels],
                               createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2)),
                CustomPlaylist(name: "Empty")]
    }

    func testRenamesOnlyNamesHoldingTheirLoginAndKeepsEverythingElse() {
        let input = stored()
        var output = CustomPlaylistManager.withoutLoginNames(input)
        // Only the names of shared entries 0 (whole address), 2 (whole address, no host), 3 (password),
        // 4 (user:password) and 5 (user@host) change; IDs, addresses, order and dates stay.
        var want = input
        for (ei, name) in [0: "example.com", 2: "Shared Stream", 3: "example.com", 4: "example.com", 5: "example.com"] {
            want[0].groups[0].entries[ei].name = name
        }
        XCTAssertEqual(output, want)
        // A user name alone ("a"), an "@", the path and a blank name don't count.
        XCTAssertEqual(output[0].groups[1].entries.map(\.name),
                       ["BBC One", "ESPN @ Night", "Kitchen Radio", "example.com/live/user/pass/5.ts", ""])
        output = CustomPlaylistManager.withoutLoginNames(output)
        XCTAssertEqual(output, want, "a second run changes nothing")
    }

    /// A password counts alone only from 4 characters: "1" would rename "BBC 1". The full address and the
    /// login forms count whatever their length.
    func testAShortPasswordAloneRenamesNothing() {
        let short = URL(string: "http://a:1@example.com/x")!
        XCTAssertFalse(ShareURLValidation.nameHoldsLogin("BBC 1", url: short))
        XCTAssertTrue(ShareURLValidation.nameHoldsLogin("Radio a:1", url: short))
        XCTAssertTrue(ShareURLValidation.nameHoldsLogin("http://a:1@example.com/x", url: short))
        XCTAssertTrue(ShareURLValidation.nameHoldsLogin("Radio secret", url: URL(string: "http://a:secret@example.com/x")!))
    }

    /// A password that is also in the host renames to that host once; the host then maps to itself.
    func testAPasswordInsideTheHostRenamesOnce() {
        let entry = entry("Example FM", "http://admin:example@example.com/1.ts")
        let once = CustomPlaylistManager.withoutLoginNames([CustomPlaylist(name: "P", groups: [
            CustomPlaylistGroup(name: "G", entries: [entry])])])
        XCTAssertEqual(once[0].groups[0].entries[0].name, "example.com")
        XCTAssertEqual(once[0].groups[0].entries[0].id, entry.id)
        XCTAssertEqual(CustomPlaylistManager.withoutLoginNames(once), once)
    }

    func testNoNameHoldsItsLoginAfterwards() {
        for entry in CustomPlaylistManager.withoutLoginNames(stored()).flatMap(\.groups).flatMap(\.entries) {
            XCTAssertFalse(ShareURLValidation.nameHoldsLogin(entry.name, url: entry.streamURL))
        }
    }

    func testNameHoldsLoginCountsTheDecodedPassword() {
        let url = URL(string: "http://user:p%40ss@example.com/1.ts")!
        XCTAssertTrue(ShareURLValidation.nameHoldsLogin("Radio p@ss", url: url))
        XCTAssertTrue(ShareURLValidation.nameHoldsLogin("Radio p%40ss", url: url))
        XCTAssertFalse(ShareURLValidation.nameHoldsLogin("Radio user", url: url))
    }

    func testLoadSavesTheRenamedPlaylistsOnce() async {
        let input = stored()
        var saved: [[CustomPlaylist]] = []
        let manager = CustomPlaylistManager(playlistLoader: { input }, playlistSaver: { saved.append($0) })
        await manager.waitUntilHydrated()
        await manager.waitUntilPersisted()
        let want = CustomPlaylistManager.withoutLoginNames(input)
        XCTAssertNotEqual(want, input)
        XCTAssertEqual(manager.playlists, want)
        XCTAssertEqual(saved, [want])
    }

    func testLoadDoesNotSaveWhenNoNameHoldsALogin() async {
        let clean = CustomPlaylistManager.withoutLoginNames(stored())
        var saves = 0
        let manager = CustomPlaylistManager(playlistLoader: { clean }, playlistSaver: { _ in saves += 1 })
        await manager.waitUntilHydrated()
        await manager.waitUntilPersisted()
        XCTAssertEqual(manager.playlists, clean)
        XCTAssertEqual(saves, 0)
    }

    /// A failed save leaves the stored file as it was (written atomically), so the next start renames again.
    func testFailedSaveKeepsTheStoredDataAndTheNextLoadRenamesAgain() async {
        let input = stored()
        let failing = CustomPlaylistManager(playlistLoader: { input }, playlistSaver: { _ in throw SaveFailed() })
        await failing.waitUntilHydrated()
        await failing.waitUntilPersisted()
        XCTAssertNotNil(failing.saveError)
        XCTAssertEqual(failing.playlists, CustomPlaylistManager.withoutLoginNames(input), "the list never shows a login")

        var saved: [[CustomPlaylist]] = []
        let next = CustomPlaylistManager(playlistLoader: { input }, playlistSaver: { saved.append($0) })
        await next.waitUntilHydrated()
        await next.waitUntilPersisted()
        XCTAssertEqual(saved, [CustomPlaylistManager.withoutLoginNames(input)])
    }

    // beads_mobilemusic-x1mr: Foundation reads http://bob:12/ss@h.example/x as host "bob", port 12, no login.
    func testRenamesALoginFoundationReadsAsHostAndPort() {
        let url = URL(string: "http://bob:12/ss@h.example/x")!
        for name in ["Radio bob:12/ss", "Radio 12/ss", "bob@h.example"] {
            XCTAssertTrue(ShareURLValidation.nameHoldsLogin(name, url: url), name)
        }
        XCTAssertFalse(ShareURLValidation.nameHoldsLogin("Kitchen Radio", url: url))
        let renamed = CustomPlaylistManager.withoutLoginNames([CustomPlaylist(name: "P", groups: [
            CustomPlaylistGroup(name: "G", entries: [entry("Radio bob:12/ss", url.absoluteString)])])])
        XCTAssertEqual(renamed[0].groups[0].entries[0].name, "Shared Stream")
    }

    /// Ordinary addresses: chosen names stay, as before x1mr.
    func testOrdinaryAddressesKeepChosenNames() {
        for address in ["http://example.com/live/1.ts", "http://alice:secret@example.com/1.ts",
                        "http://example.com/x?u=alice@example.org", "http://example.com:8080/x",
                        "http://[2001:db8::1]:8080/x", "http://example.com:8080/live/alice/secret/1.ts"] {
            let url = URL(string: address)!
            for name in ["Kitchen Radio", "BBC 1", "ESPN @ Night", "alice"] {
                XCTAssertFalse(ShareURLValidation.nameHoldsLogin(name, url: url), "\(name) \(address)")
            }
        }
    }
}
