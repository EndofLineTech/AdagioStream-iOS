import XCTest
@testable import AdagioStream

/// beads_mobilemusic-nnbj (Android p624, 70sd): a change made in a sheet is shown only once it is
/// stored, and the sheet gets the reason it was not, so it can stay open with what was typed.
@MainActor
final class CustomPlaylistSaveTests: XCTestCase {
    private struct Failure: Error {}

    /// The disk, a saver that fails while `full`, and how many saves were tried.
    private final class Disk {
        var stored: [CustomPlaylist]
        var full = false
        var saves = 0
        /// Only this save (counted from 1) fails.
        var failSave: Int?
        /// The next save waits until `release` is called.
        var holdNext = false
        /// Only this save (counted from 1) waits until `release` is called.
        var holdSave: Int?
        var release: (() -> Void)?
        init(_ stored: [CustomPlaylist]) { self.stored = stored }
    }

    private func manager(_ disk: Disk) async -> CustomPlaylistManager {
        let manager = CustomPlaylistManager(
            playlistLoader: { disk.stored },
            playlistSaver: { playlists in
                disk.saves += 1
                if disk.holdNext || disk.saves == disk.holdSave {
                    disk.holdNext = false
                    await withCheckedContinuation { c in disk.release = { c.resume() } }
                }
                if disk.full || disk.saves == disk.failSave { throw Failure() }
                disk.stored = playlists
            }
        )
        await manager.waitUntilHydrated()
        return manager
    }

    private let failed = "Could not save your playlists."
    private let gone = "That playlist or group no longer exists."

    func testAFailedChangeIsNotShownAndSaysWhy() async {
        let group = CustomPlaylistGroup(name: "Group")
        let old = CustomPlaylist(name: "Old", groups: [group])
        let disk = Disk([old])
        let manager = await manager(disk)
        disk.full = true
        let entry = CustomPlaylistEntry(name: "Stream", streamURL: URL(string: "https://a.example/1")!)

        let reasons = [
            await manager.saveNewPlaylist(CustomPlaylist(name: "New")),
            await manager.saveRename(of: old.id, to: "Renamed"),
            await manager.saveNewGroup(CustomPlaylistGroup(name: "Second"), in: old.id),
            await manager.saveGroupRename(group.id, to: "Renamed", in: old.id),
            await manager.saveNewEntry(entry, to: group.id, in: old.id),
        ]

        XCTAssertEqual(reasons, Array(repeating: failed, count: 5))
        XCTAssertEqual(manager.playlists, [old])
        XCTAssertEqual(disk.stored, [old])
        // The sheet says it: no app-wide alert as well.
        XCTAssertNil(manager.saveError)
    }

    func testAStoredChangeIsShown() async {
        let disk = Disk([])
        let manager = await manager(disk)
        let playlist = CustomPlaylist(name: "New")
        let group = CustomPlaylistGroup(name: "Group")
        let entry = CustomPlaylistEntry(name: "Stream", streamURL: URL(string: "https://a.example/1")!)

        let created = await manager.saveNewPlaylist(playlist)
        let renamed = await manager.saveRename(of: playlist.id, to: "Renamed")
        let grouped = await manager.saveNewGroup(group, in: playlist.id)
        let regrouped = await manager.saveGroupRename(group.id, to: "Group 2", in: playlist.id)
        let added = await manager.saveNewEntry(entry, to: group.id, in: playlist.id)

        XCTAssertEqual([created, renamed, grouped, regrouped, added], [nil, nil, nil, nil, nil])
        XCTAssertEqual(manager.playlists, disk.stored)
        XCTAssertEqual(disk.stored.map(\.name), ["Renamed"])
        XCTAssertEqual(disk.stored[0].groups.map(\.name), ["Group 2"])
        XCTAssertEqual(disk.stored[0].groups[0].entries, [entry])
    }

    /// 70sd: adding to a playlist or group that is not there says so, and stores nothing.
    func testAddingToWhatIsGoneSaysSo() async {
        let old = CustomPlaylist(name: "Old")
        let disk = Disk([old])
        let manager = await manager(disk)
        let entry = CustomPlaylistEntry(name: "Stream", streamURL: URL(string: "https://a.example/1")!)

        let noPlaylist = await manager.saveNewGroup(CustomPlaylistGroup(name: "Group"), in: UUID())
        let noGroup = await manager.saveNewEntry(entry, to: UUID(), in: old.id)

        XCTAssertEqual([noPlaylist, noGroup], [gone, gone])
        XCTAssertEqual(disk.saves, 0)
        XCTAssertEqual(manager.playlists, [old])
    }

    // MARK: - Add to Playlist (8hl5, Android z1na)

    private let channel = Channel(id: "c1", name: "BBC", streamURL: URL(string: "https://a.example/bbc")!)

    func testAddingAChannelThatFailsToSaveChangesNothing() async {
        let old = CustomPlaylist(name: "Old", groups: [CustomPlaylistGroup(name: "Group")])
        let disk = Disk([old])
        let manager = await manager(disk)
        disk.full = true

        let reason = await manager.addChannel(channel, to: old.groups[0].id, in: old.id)

        XCTAssertEqual(reason, failed)
        XCTAssertEqual(manager.playlists, [old])
        XCTAssertEqual(disk.stored, [old])
        XCTAssertNil(manager.saveError)
    }

    func testAddingAChannelIsShownOnceStored() async {
        let old = CustomPlaylist(name: "Old", groups: [CustomPlaylistGroup(name: "Group")])
        let disk = Disk([old])
        let manager = await manager(disk)

        let reason = await manager.addChannel(channel, to: old.groups[0].id, in: old.id)

        XCTAssertNil(reason)
        XCTAssertEqual(disk.stored[0].groups[0].entries.map(\.sourceChannelID), ["c1"])
        XCTAssertEqual(manager.playlists, disk.stored)
    }

    func testAddingAChannelToWhatIsGoneSaysSo() async {
        let old = CustomPlaylist(name: "Old", groups: [CustomPlaylistGroup(name: "Group")])
        let disk = Disk([old])
        let manager = await manager(disk)

        let noPlaylist = await manager.addChannel(channel, to: old.groups[0].id, in: UUID())
        let noGroup = await manager.addChannel(channel, to: UUID(), in: old.id)

        XCTAssertEqual([noPlaylist, noGroup], [gone, gone])
        XCTAssertEqual(disk.saves, 0)
        XCTAssertEqual(manager.playlists, [old])
    }

    /// Renaming what is gone has nothing left to change: closes, stores nothing (Android p624).
    func testRenamingWhatIsGoneStoresNothing() async {
        let disk = Disk([])
        let manager = await manager(disk)

        let playlist = await manager.saveRename(of: UUID(), to: "Name")
        let group = await manager.saveGroupRename(UUID(), to: "Name", in: UUID())

        XCTAssertEqual([playlist, group], [nil, nil])
        XCTAssertEqual(disk.saves, 0)
    }

    /// Stored playlists that can't be read are not replaced; the sheet says why.
    func testUnreadPlaylistsAreNotReplaced() async {
        let manager = CustomPlaylistManager(playlistLoader: { throw Failure() }, playlistSaver: { _ in XCTFail("saved") })
        await manager.waitUntilHydrated()

        let reason = await manager.saveNewPlaylist(CustomPlaylist(name: "New"))

        XCTAssertNotNil(reason)
        XCTAssertEqual(reason, manager.refusedMessage)
        XCTAssertEqual(manager.playlists, [])
    }

    /// One save per change, after the changes before it, which it doesn't undo.
    func testASheetSaveComesAfterTheChangesBeforeIt() async {
        let first = CustomPlaylist(name: "First")
        let second = CustomPlaylist(name: "Second")
        let disk = Disk([first, second])
        let manager = await manager(disk)

        manager.deletePlaylist(first.id)
        let reason = await manager.saveNewPlaylist(CustomPlaylist(name: "New"))
        await manager.waitUntilPersisted()

        XCTAssertNil(reason)
        XCTAssertEqual(disk.saves, 2)
        XCTAssertEqual(disk.stored.map(\.name), ["Second", "New"])
        XCTAssertEqual(manager.playlists, disk.stored)
    }

    /// The list stays usable while a sheet's change is written: a delete made meanwhile stays
    /// deleted, in memory and on disk, and the sheet's change is kept.
    func testAChangeMadeDuringTheWriteIsKept() async {
        let first = CustomPlaylist(name: "First")
        let second = CustomPlaylist(name: "Second")
        let disk = Disk([first, second])
        let manager = await manager(disk)
        disk.holdNext = true

        let saving = Task { await manager.saveNewPlaylist(CustomPlaylist(name: "New")) }
        while disk.release == nil { await Task.yield() }
        manager.deletePlaylist(first.id)
        disk.release?()
        let reason = await saving.value
        await manager.waitUntilPersisted()

        XCTAssertNil(reason)
        XCTAssertEqual(manager.playlists.map(\.name), ["Second", "New"])
        XCTAssertEqual(manager.playlists, disk.stored)
    }

    /// Yields until `condition` holds, failing after a bounded number of tries.
    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("timed out", file: file, line: line)
    }

    /// 2e3f: a reorder and a move back during the pop-up's write leave the list as it was, but they
    /// were saved without the add; the add is saved again after them.
    func testAnAddSurvivesAReorderAndMoveBackDuringTheWrite() async {
        let old = CustomPlaylist(name: "Old", groups: [CustomPlaylistGroup(name: "Group")])
        let other = CustomPlaylist(name: "Other")
        let disk = Disk([old, other])
        let manager = await manager(disk)
        disk.holdNext = true

        let saving = Task { await manager.addChannel(channel, to: old.groups[0].id, in: old.id) }
        await until { disk.release != nil }
        manager.movePlaylists(from: [0], to: 2)
        manager.movePlaylists(from: [0], to: 2)
        disk.release?()
        let reason = await saving.value
        await manager.waitUntilPersisted()

        XCTAssertNil(reason)
        XCTAssertEqual(disk.stored.map(\.name), ["Old", "Other"])
        XCTAssertEqual(disk.stored.first?.groups.first?.entries.map(\.sourceChannelID), ["c1"])
        XCTAssertEqual(manager.playlists, disk.stored)
    }

    /// 2e3f: when the add is saved again after a change made during its write, the pop-up says
    /// saved only once that save is done.
    func testSavedIsReportedOnlyAfterTheSaveAgain() async {
        let old = CustomPlaylist(name: "Old", groups: [CustomPlaylistGroup(name: "Group")])
        let other = CustomPlaylist(name: "Other")
        let disk = Disk([old, other])
        let manager = await manager(disk)
        disk.holdNext = true
        var done = false

        let saving = Task {
            let reason = await manager.addChannel(channel, to: old.groups[0].id, in: old.id)
            done = true
            return reason
        }
        await until { disk.release != nil }
        manager.deletePlaylist(other.id)
        disk.holdSave = 3
        let first = disk.release
        disk.release = nil
        first?()
        await until { disk.release != nil || done }
        XCTAssertFalse(done, "saved reported before the save again finished")
        await until { disk.release != nil }
        disk.release?()
        let reason = await saving.value

        XCTAssertNil(reason)
        XCTAssertEqual(disk.saves, 3)
        XCTAssertEqual(disk.stored.map(\.name), ["Old"])
        XCTAssertEqual(disk.stored.first?.groups.first?.entries.map(\.sourceChannelID), ["c1"])
    }

    /// 2e3f: if that save fails, the pop-up says so rather than saved.
    func testAFailedSaveAgainIsReported() async {
        let old = CustomPlaylist(name: "Old", groups: [CustomPlaylistGroup(name: "Group")])
        let other = CustomPlaylist(name: "Other")
        let disk = Disk([old, other])
        let manager = await manager(disk)
        disk.holdNext = true
        disk.failSave = 3

        let saving = Task { await manager.addChannel(channel, to: old.groups[0].id, in: old.id) }
        await until { disk.release != nil }
        manager.deletePlaylist(other.id)
        disk.release?()
        let reason = await saving.value
        await manager.waitUntilPersisted()

        XCTAssertEqual(reason, failed)
        XCTAssertEqual(disk.saves, 3)
        // The pop-up says it: no app-wide alert as well.
        XCTAssertNil(manager.saveError)
    }

    /// 2e3f: Delete All Data during the pop-up's write clears the list without a save; the pop-up's
    /// write must not bring the deleted playlists back, in memory or with the next save.
    func testDeleteAllDuringTheWriteRestoresNothing() async {
        let old = CustomPlaylist(name: "Old", groups: [CustomPlaylistGroup(name: "Group")])
        let disk = Disk([old])
        let manager = await manager(disk)
        disk.holdNext = true

        let saving = Task { await manager.addChannel(channel, to: old.groups[0].id, in: old.id) }
        await until { disk.release != nil }
        NotificationCenter.default.post(name: .didDeleteAllData, object: nil)
        await until { manager.playlists.isEmpty }
        disk.release?()
        _ = await saving.value
        XCTAssertEqual(manager.playlists, [])
        _ = manager.createPlaylist(name: "Next")
        await manager.waitUntilPersisted()

        XCTAssertEqual(manager.playlists.map(\.name), ["Next"])
        XCTAssertEqual(disk.stored.map(\.name), ["Next"])
    }

    // MARK: New Group in an add sheet also adds the item (7g2q, Android z1na)

    private let entry = CustomPlaylistEntry(name: "Stream", streamURL: URL(string: "https://a.example/1")!)

    func testNewGroupAddsTheItemIntoIt() async {
        let old = CustomPlaylist(name: "Old")
        let disk = Disk([old])
        let manager = await manager(disk)
        let group = CustomPlaylistGroup(name: "Group")

        let failure = await manager.saveNewGroup(group, adding: entry, in: old.id)

        XCTAssertNil(failure)
        XCTAssertEqual(disk.stored[0].groups.map(\.id), [group.id])
        XCTAssertEqual(disk.stored[0].groups[0].entries.map(\.id), [entry.id])
        XCTAssertEqual(manager.playlists, disk.stored)
    }

    func testNewGroupThatFailsToSaveAddsNothing() async {
        let old = CustomPlaylist(name: "Old")
        let disk = Disk([old])
        let manager = await manager(disk)
        disk.failSave = 1

        let failure = await manager.saveNewGroup(CustomPlaylistGroup(name: "Group"), adding: entry, in: old.id)

        XCTAssertEqual(failure, .group(failed))
        XCTAssertEqual(disk.saves, 1)
        XCTAssertEqual(manager.playlists, [old])
        XCTAssertEqual(disk.stored, [old])
    }

    /// As Android: the stored group is kept, so adding again goes into it rather than making a second one.
    func testNewGroupKeptWhenTheAddFails() async {
        let old = CustomPlaylist(name: "Old")
        let disk = Disk([old])
        let manager = await manager(disk)
        disk.failSave = 2
        let group = CustomPlaylistGroup(name: "Group")

        let failure = await manager.saveNewGroup(group, adding: entry, in: old.id)

        XCTAssertEqual(failure, .entry(failed))
        XCTAssertEqual(disk.stored[0].groups, [group])
        XCTAssertEqual(manager.playlists, disk.stored)
    }

    func testNewGroupInAPlaylistThatIsGoneSaysSo() async {
        let disk = Disk([])
        let manager = await manager(disk)

        let failure = await manager.saveNewGroup(CustomPlaylistGroup(name: "Group"), adding: entry, in: UUID())

        XCTAssertEqual(failure, .group(gone))
        XCTAssertEqual(disk.saves, 0)
    }
}
