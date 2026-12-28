// beads_mobilemusic-yaaf — server playlist rename/delete dialogs, shared by the
// list and detail screens; copy and rules match Android.

import XCTest
@testable import AdagioStream

final class ServerPlaylistDialogTests: XCTestCase {

    func testDeleteCopyMatchesAndroid() {
        XCTAssertEqual(ServerPlaylistDialogs.deleteTitle, "Delete Playlist?")
        XCTAssertEqual(ServerPlaylistDialogs.deleteMessage(for: "Road Trip"),
                       "\"Road Trip\" will be permanently deleted from Navidrome.")
    }

    func testRenameNeedsANewNonBlankName() {
        XCTAssertTrue(ServerPlaylistDialogs.canRename("Zen", from: "Chill"))
        XCTAssertTrue(ServerPlaylistDialogs.canRename("  Zen ", from: "Chill"))
        XCTAssertFalse(ServerPlaylistDialogs.canRename("", from: "Chill"), "empty")
        XCTAssertFalse(ServerPlaylistDialogs.canRename("   \n", from: "Chill"), "blank")
        XCTAssertFalse(ServerPlaylistDialogs.canRename("Chill", from: "Chill"), "unchanged")
        XCTAssertFalse(ServerPlaylistDialogs.canRename(" Chill ", from: "Chill"), "unchanged once trimmed")
    }
}
