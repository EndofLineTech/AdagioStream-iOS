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
        ])
        let channels = CustomPlaylistGroup(name: "Channels", entries: [
            entry("BBC One", "http://example.com/live/user/pass/4.ts", channel: "c4"),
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
        // IDs are random per call to stored(): compare against input with the expected names applied.
        var want = input
        for (gi, renames) in [[0: "example.com", 2: "Shared Stream", 3: "example.com"], [1: "example.com"]].enumerated() {
            for (ei, name) in renames { want[0].groups[gi].entries[ei].name = name }
        }
        XCTAssertEqual(output, want)
        // Names the user chose stay as they were; a blank name holds no login and stays too.
        XCTAssertEqual(output[0].groups[0].entries[1].name, "Kitchen Radio")
        XCTAssertEqual(output[0].groups[1].entries[0].name, "BBC One")
        XCTAssertEqual(output[0].groups[1].entries[2].name, "")
        output = CustomPlaylistManager.withoutLoginNames(output)
        XCTAssertEqual(output, want, "a second run changes nothing")
    }

    func testNoRenamedNameHoldsItsLogin() {
        for entry in CustomPlaylistManager.withoutLoginNames(stored()).flatMap(\.groups).flatMap(\.entries) {
            for piece in ["user:pass", "pass@", "/live/user/pass", "pass/"] {
                XCTAssertFalse(entry.name.contains(piece))
            }
        }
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
}
