import XCTest
@testable import AdagioStream

/// beads_mobilemusic-wejo: channel IDs across accounts, and the saved data that holds them.
@MainActor
final class ChannelIDsTests: XCTestCase {
    private typealias Keys = Constants.StorageKeys
    private let persistence = PersistenceService.shared
    private let settingsFile = "channel-ids-tests-settings.json"
    private let recordFile = "channelIDs.json"
    private struct Offline: Error {}
    /// Runs once, while the next load waits for a server.
    private var duringLoad: (() async -> Void)?

    /// What each account's server sends; nil fails.
    private var servers: [UUID: [Channel]?] = [:]
    /// The stored custom playlists.
    private var playlists: [CustomPlaylist] = []
    private let first = Provider(name: "First", type: ChannelIDsTests.xtream("one"))
    private let second = Provider(name: "Second", type: ChannelIDsTests.xtream("two"))

    override func setUp() async throws {
        await clear()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ChannelIDsTests"))
        LastPlayedItem.defaults = defaults
        ChannelIDRecord.defaults = defaults
        LastPlayedItem.clear()
    }

    override func tearDown() async throws {
        await clear()
        LastPlayedItem.clear()
        LastPlayedItem.defaults = .standard
        ChannelIDRecord.defaults = .standard
    }

    private func clear() async {
        let folder = await persistence.baseDirectoryURL()
        for file in [Keys.favorites, Keys.enabledGroups, Keys.favoriteGroups, recordFile, settingsFile] {
            try? setWritable(true, folder)
            await persistence.delete(file, keepingCopy: false)
        }
        await persistence.deleteSetAsideFiles()
        UserDefaults().removePersistentDomain(forName: "ChannelIDsTests")
    }

    // MARK: - Every channel of every account

    func testTwoXtreamAccountsWithTheSameStreamNumbersKeepAllChannels() async {
        servers = [first.id: channels("one", 1, 2, 3), second.id: channels("two", 1, 2, 3)]
        let manager = await load([first, second])
        XCTAssertEqual(manager.channels.map(\.name), ["one 1", "one 2", "one 3", "two 1", "two 2", "two 3"])
        XCTAssertEqual(Set(manager.channels.map(\.id)).count, 6)
        XCTAssertEqual(manager.channels.prefix(3).map(\.id), ["1", "2", "3"])
        XCTAssertNotNil(manager.channels.last.flatMap { Channel.scope(ofSaved: $0.id) })
        XCTAssertEqual(manager.channels.map(\.sourceID), ["1", "2", "3", "1", "2", "3"])
        XCTAssertEqual(manager.channels.last?.epgKey, "stream:3")
    }

    func testOneAccountKeepsItsIDs() async throws {
        try await persistence.save(["2"], to: Keys.favorites)
        servers = [first.id: channels("one", 1, 2)]
        let manager = await load([Provider(name: "Music", type: .subsonic(host: Self.url("m"), username: "", password: "")), first])
        XCTAssertEqual(manager.channels.map(\.id), ["1", "2"])
        XCTAssertEqual(manager.favoriteChannels.map(\.id), ["2"])
        await assertFavorites(["2"])
    }

    func testIDsDoNotDependOnWhichAccountsLoad() async {
        servers = [first.id: nil, second.id: channels("two", 1)]
        let failing = await load([first, second])
        let expected = failing.channels.map(\.id)
        XCTAssertNotNil(expected.first.flatMap(Channel.scope(ofSaved:)))

        var off = first
        off.isEnabled = false
        let disabled = await load([off, second])
        XCTAssertEqual(disabled.channels.map(\.id), expected)
        let deleted = await load([second])
        XCTAssertEqual(deleted.channels.map(\.id), expected)
    }

    /// Accounts come back in another order, for example through iCloud.
    func testTheFirstAccountIsChosenOnce() async {
        servers = [first.id: channels("one", 1), second.id: channels("two", 1)]
        _ = await load([first, second])
        let manager = await load([second, first])
        XCTAssertEqual(manager.channels.map(\.sourceID), ["1", "1"])
        XCTAssertNotNil(Channel.scope(ofSaved: manager.channels[0].id))
        XCTAssertEqual(manager.channels[1].id, "1")
    }

    /// Point 2 of the review: someone deletes their only account and adds another provider.
    /// The old favourites are hidden, not deleted, and come back with the old account; the
    /// same when iCloud Keychain replaces the account list.
    func testSwitchingProviderHidesTheOldFavouritesUntilTheAccountComesBack() async throws {
        for viaICloud in [false, true] {
            await clear()
            servers = [first.id: channels("one", 1, 5)]
            let (manager, model) = try await starFive(of: first, [first])
            let saved = await favorites()
            let other = Provider(name: "Other", type: second.type)
            servers[other.id] = channels("two", 1, 5)
            if viaICloud {
                manager.providers = [other]
                await manager.loadChannels()
            } else {
                await delete(first, from: manager)
                let added = await manager.addProvider(other, enableAllGroups: true)
                XCTAssertTrue(added)
            }
            XCTAssertEqual(manager.channels.map(\.name), ["two 1", "two 5"])
            assertFive(is: nil, manager, model)
            await assertFavorites(saved)
            // Also after a restart.
            let restarted = await load(manager.providers)
            XCTAssertTrue(restarted.favoriteChannels.isEmpty)

            // The old account comes back: its favourites show again, next to the new one's.
            let back = Provider(name: first.name, type: first.type)
            servers[back.id] = channels("one", 1, 5)
            if viaICloud {
                manager.providers = [other, back]
                await manager.loadChannels()
            } else {
                await addAgain(first, to: manager)
            }
            assertFive(is: "one 5", manager, model)
            await assertFavorites(saved)
        }
    }

    // MARK: - Accounts with one login (beads_mobilemusic-00um: favourites are per account)

    func testTwoAccountsWithTheSameLoginKeepTheirOwnFavourites() async throws {
        let twin = Provider(name: "Again", type: first.type)
        servers = [first.id: channels("one", 1, 5), twin.id: channels("one", 1, 5)]
        let (manager, model) = try await starFive(of: twin, [first, twin])
        XCTAssertEqual(manager.channels.map(\.name), ["one 1", "one 5", "one 1", "one 5"])
        XCTAssertEqual(Set(manager.channels.map { Channel.scope(ofSaved: $0.id) }).count, 2)
        XCTAssertEqual(manager.favoriteChannels.map(\.providerID), [twin.id])
        let restarted = await load([first, twin])
        XCTAssertEqual(restarted.favoriteChannels.map(\.providerID), [twin.id])

        // The star never shows on the other account: with the twin off, or deleted.
        var off = twin
        off.isEnabled = false
        assertFive(is: nil, await load([first, off]), model)
        await delete(twin, from: manager)
        assertFive(is: nil, manager, model)
        // A new account with the login gets the deleted one's favourites back.
        await addAgain(twin, to: manager)
        assertFive(is: "one 5", manager, model)
        XCTAssertNotEqual(manager.favoriteChannels.first?.providerID, first.id)
    }

    /// Several deleted accounts with one login: an account added again takes the earliest
    /// free scope of its login; an account that is there never gives its scope up.
    func testAccountsWithOneLoginDeletedAndAddedAgain() async throws {
        let twin = Provider(name: "Again", type: first.type)
        servers = [first.id: channels("one", 1, 5), twin.id: channels("one", 1, 5)]
        let manager = await load([first, twin])
        await manager.toggleFavorite(try XCTUnwrap(manager.channels.first { $0.providerID == first.id && $0.sourceID == "5" }))
        await manager.toggleFavorite(try XCTUnwrap(manager.channels.first { $0.providerID == twin.id && $0.sourceID == "1" }))
        let saved = await favorites()
        for account in [twin, first] { await delete(account, from: manager) }
        await addAgain(first, to: manager)
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["one 5"])
        await addAgain(first, to: manager)
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["one 5", "one 1"])
        XCTAssertEqual(Set(manager.favoriteChannels.map(\.providerID)).count, 2)
        // A third one starts empty: neither of the others gives its scope up.
        await addAgain(first, to: manager)
        XCTAssertEqual(manager.channels.count, 6)
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["one 5", "one 1"])
        await assertFavorites(saved)
    }

    /// Before beads_mobilemusic-00um accounts with one login shared its scope. The first of them
    /// in the list keeps it and the favourites; the others start empty. Nothing is rewritten.
    func testAnUpdateLeavesSharedFavouritesWithTheFirstAccount() async throws {
        let third = Provider(name: "Third", type: Self.xtream("three"))
        let firstTwin = Provider(name: "Again", type: first.type)
        let secondTwin = Provider(name: "Again", type: second.type)
        servers = [first.id: channels("one", 1, 5), firstTwin.id: channels("one", 1, 5), second.id: channels("two", 1, 5),
                   secondTwin.id: channels("two", 1, 5), third.id: channels("three", 1, 5)]
        let old = await load([first, second, third])
        for channel in old.channels where channel.sourceID == "5" { await old.toggleFavorite(channel) }
        await delete(third, from: old)
        let saved = await favorites()
        try await makeRecordOlder(sharing: [firstTwin.id: first.id, secondTwin.id: second.id])

        var manager = old
        for _ in 0..<2 { // also after a restart
            manager = await load([first, firstTwin, second, secondTwin])
            XCTAssertEqual(manager.favoriteChannels.map(\.providerID), [first.id, second.id])
            XCTAssertEqual(Set(manager.channels.map { Channel.scope(ofSaved: $0.id) }).count, 4)
            await assertFavorites(saved)
        }
        // A login deleted before the update still gets its favourites back.
        await addAgain(third, to: manager)
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["one 5", "two 5", "three 5"])
        await assertFavorites(saved)
    }

    /// Of the accounts that shared a scope the first in the list keeps it, also when that is
    /// the twin added later.
    func testAnUpdateGivesASharedScopeToTheFirstInTheList() async throws {
        let firstTwin = Provider(name: "Again", type: first.type)
        let secondTwin = Provider(name: "Again", type: second.type)
        servers = [first.id: channels("one", 1, 5), firstTwin.id: channels("one", 1, 5), second.id: channels("two", 1, 5),
                   secondTwin.id: channels("two", 1, 5)]
        let old = await load([first, second])
        for channel in old.channels where channel.sourceID == "5" { await old.toggleFavorite(channel) }
        let saved = await favorites()
        try await makeRecordOlder(sharing: [firstTwin.id: first.id, secondTwin.id: second.id])
        let manager = await load([firstTwin, first, secondTwin, second])
        XCTAssertEqual(manager.favoriteChannels.map(\.providerID), [firstTwin.id, secondTwin.id])
        await assertFavorites(saved)
    }

    /// The edit rule of the version before beads_mobilemusic-00um, for an account edited before
    /// the update was first loaded: it keeps its scope unless another account has the old login.
    func testAnUpdateReadsAnEditAsTheOlderVersionDid() async throws {
        let twin = Provider(name: "Again", type: first.type)
        for hasTwin in [false, true] {
            await clear()
            servers = [first.id: channels("one", 1, 5), twin.id: channels("one", 1, 5), second.id: channels("two", 1, 5)]
            let old = await load([first, second])
            for channel in old.channels where channel.sourceID == "5" { await old.toggleFavorite(channel) }
            try await makeRecordOlder(sharing: hasTwin ? [twin.id: first.id] : [:])
            var edited = first
            edited.type = Self.xtream("three")
            servers[first.id] = channels("three", 1, 5)
            let manager = await load(hasTwin ? [edited, twin, second] : [edited, second])
            XCTAssertEqual(manager.favoriteChannels.map(\.name), [hasTwin ? "one 5" : "three 5", "two 5"])
            XCTAssertEqual(manager.favoriteChannels.first?.providerID, hasTwin ? twin.id : first.id)
        }
    }

    /// Each account's favourite is its own row, also with the same address, and un-starring one
    /// leaves the other's (beads_mobilemusic-00um review, as on Android).
    func testUnstarringOneOfTwoAccountsWithOneLoginKeepsTheOthersStar() async throws {
        let twin = Provider(name: "Again", type: first.type)
        for isFromFavorites in [false, true] {
            await clear()
            servers = [first.id: channels("one", 1, 5), twin.id: channels("one", 1, 5)]
            let manager = await load([first, twin])
            for channel in manager.channels where channel.sourceID == "5" { await manager.toggleFavorite(channel) }
            XCTAssertEqual(manager.favoriteChannels.map(\.providerID), [first.id, twin.id])
            let twinFive = try XCTUnwrap(manager.channels.first { $0.providerID == twin.id && $0.sourceID == "5" })
            if isFromFavorites {
                manager.removeFavorite(at: IndexSet(integer: 0))
            } else {
                await manager.toggleFavorite(try XCTUnwrap(manager.channels.first { $0.providerID == first.id && $0.sourceID == "5" }))
            }
            XCTAssertEqual(manager.favoriteChannels.map(\.providerID), [twin.id])
            var waits = 0 // removeFavorite saves in a task
            while await favorites() != [twinFive.id], waits < 100 { waits += 1; try await Task.sleep(for: .milliseconds(10)) }
            await assertFavorites([twinFive.id])
            let restarted = await load([first, twin])
            XCTAssertEqual(restarted.favoriteChannels.map(\.id), [twinFive.id])
        }
    }

    // MARK: - Custom-playlist copies (beads_mobilemusic-srbr: tied to their channel, as on Android)

    /// Both accounts' channel 5 and a playlist copy of `copied`'s are starred, `first`'s first.
    private func starCopy(of copied: (ProviderManager) -> Channel?, recordSource: Bool = true, copyFirst: Bool = false,
                          _ accounts: [Provider]) async throws -> (ProviderManager, copy: Channel) {
        let before = await load(accounts)
        let source = try XCTUnwrap(copied(before))
        let entry = CustomPlaylistEntry(name: "My five", streamURL: source.streamURL,
                                        sourceChannelID: recordSource ? source.id : nil)
        playlists = [CustomPlaylist(name: "Mine", groups: [CustomPlaylistGroup(name: "Mine", entries: [entry])])]
        // Saved as by #116, where a copy had its own star: tapping both now taps one favourite.
        let fives = try accounts.map { account in try XCTUnwrap(five(of: account)(before)).id }
        let copyID = entry.id.uuidString
        try await persistence.save(copyFirst ? [copyID] + fives : fives + [copyID], to: Keys.favorites)
        let manager = await load(accounts)
        let copy = try XCTUnwrap(manager.channels.first { $0.id == copyID })
        return (manager, copy)
    }

    private func five(of account: Provider) -> (ProviderManager) -> Channel? {
        { $0.channels.first { $0.providerID == account.id && $0.sourceID == "5" } }
    }

    func testAPlaylistCopyGoesWithTheAccountItWasCopiedFrom() async throws {
        let twin = Provider(name: "Again", type: first.type)
        servers = [first.id: channels("one", 1, 5), twin.id: channels("one", 1, 5)]
        let (manager, copy) = try await starCopy(of: five(of: twin), [first, twin])
        let twinFive = try XCTUnwrap(five(of: twin)(manager))
        XCTAssertEqual(manager.favoriteChannels.map(\.providerID), [first.id, twin.id])

        // Un-starring the other account's channel leaves the copy.
        await manager.toggleFavorite(try XCTUnwrap(five(of: first)(manager)))
        await assertFavorites([twinFive.id, copy.id])
        XCTAssertEqual(manager.favoriteChannels.map(\.providerID), [twin.id])

        // Its account deleted, the copy shows by itself; added again, it is that account's again.
        await delete(twin, from: manager)
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [copy.id])
        await addAgain(twin, to: manager)
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [twinFive.id])

        // Un-starring its own channel un-stars it, as on Android, where they are one favourite.
        await manager.toggleFavorite(try XCTUnwrap(manager.channels.first { $0.id == twinFive.id }))
        await assertFavorites([])
    }

    /// Starred first, the copy's row never takes the other account's channel by address.
    func testAPlaylistCopyStarredFirstKeepsToItsAccount() async throws {
        let twin = Provider(name: "Again", type: first.type)
        servers = [first.id: channels("one", 1, 5), twin.id: channels("one", 1, 5)]
        let (manager, copy) = try await starCopy(of: five(of: twin), copyFirst: true, [first, twin])
        let twinFive = try XCTUnwrap(five(of: twin)(manager))
        await manager.toggleFavorite(try XCTUnwrap(five(of: first)(manager)))
        await assertFavorites([copy.id, twinFive.id])
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [twinFive.id])
    }

    /// Playlist copies with a recorded source and that source are one favourite (beads_mobilemusic-bj26,
    /// Android's favoriteKey). A copy of `twin`'s 5 in a playlist; `first`'s 5 is starred and never changes.
    private func copyOfTwinFive() async throws -> (ProviderManager, twin: Provider, copy: () -> Channel?, twinFive: () -> Channel?) {
        let twin = Provider(name: "Again", type: first.type)
        servers = [first.id: channels("one", 1, 5), twin.id: channels("one", 1, 5)]
        let before = await load([first, twin])
        let source = try XCTUnwrap(five(of: twin)(before))
        let entry = CustomPlaylistEntry(name: "My five", streamURL: source.streamURL, sourceChannelID: source.id)
        playlists = [CustomPlaylist(name: "Mine", groups: [CustomPlaylistGroup(name: "Mine", entries: [entry])])]
        let manager = await load([first, twin])
        await manager.toggleFavorite(try XCTUnwrap(five(of: first)(manager)))
        return (manager, twin, { manager.channels.first { $0.id == entry.id.uuidString } },
                { [first] in manager.channels.first { $0.providerID != nil && $0.providerID != first.id && $0.sourceID == "5" } })
    }

    func testStarringTheSourceStarsItsCopyAndTheCopysStarUnstarsBoth() async throws {
        let (manager, _, copy, twinFive) = try await copyOfTwinFive()
        let firstFive = try XCTUnwrap(five(of: first)(manager))
        await manager.toggleFavorite(try XCTUnwrap(twinFive()))
        XCTAssertEqual(copy()?.isFavorite, true)
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [firstFive.id, twinFive()?.id])

        await manager.toggleFavorite(try XCTUnwrap(copy()))
        XCTAssertEqual(copy()?.isFavorite, false)
        XCTAssertEqual(twinFive()?.isFavorite, false)
        XCTAssertEqual(five(of: first)(manager)?.isFavorite, true)
        await assertFavorites([firstFive.id])
    }

    func testStarringACopyStarsItsSource() async throws {
        let (manager, _, copy, twinFive) = try await copyOfTwinFive()
        let firstFive = try XCTUnwrap(five(of: first)(manager))
        await manager.toggleFavorite(try XCTUnwrap(copy()))
        XCTAssertEqual(twinFive()?.isFavorite, true)
        XCTAssertEqual(copy()?.isFavorite, true)
        // The source's key is stored, as on Android.
        await assertFavorites([firstFive.id, try XCTUnwrap(twinFive()).id])
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [firstFive.id, twinFive()?.id])
        await manager.toggleFavorite(try XCTUnwrap(twinFive()))
        XCTAssertEqual(copy()?.isFavorite, false)
        await assertFavorites([firstFive.id])
    }

    /// Its source's account deleted, a starred copy stands alone; added again, they are one again.
    func testACopysStarWhenItsSourceAccountIsDeletedAndAddedAgain() async throws {
        let (manager, twin, copy, twinFive) = try await copyOfTwinFive()
        let firstFive = try XCTUnwrap(five(of: first)(manager))
        await manager.toggleFavorite(try XCTUnwrap(twinFive()))
        let saved = await favorites()
        await delete(twin, from: manager)
        XCTAssertEqual(copy()?.isFavorite, true)
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [firstFive.id, copy()?.id])
        await addAgain(twin, to: manager)
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [firstFive.id, twinFive()?.id])
        XCTAssertEqual(copy()?.isFavorite, true)
        await assertFavorites(saved)

        // Un-starred while its account is gone: nothing comes back with the account.
        let again = try XCTUnwrap(manager.providers.first { $0.name == twin.name })
        await delete(again, from: manager)
        await manager.toggleFavorite(try XCTUnwrap(copy()))
        XCTAssertEqual(copy()?.isFavorite, false)
        await assertFavorites([firstFive.id])
        await addAgain(again, to: manager)
        XCTAssertEqual(twinFive()?.isFavorite, false)
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [firstFive.id])
    }

    /// Starred with the source account gone, then the account added again.
    func testACopyStarredWhileItsSourceAccountIsGone() async throws {
        let (manager, twin, copy, twinFive) = try await copyOfTwinFive()
        let firstFive = try XCTUnwrap(five(of: first)(manager))
        await delete(twin, from: manager)
        await manager.toggleFavorite(try XCTUnwrap(copy()))
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [firstFive.id, copy()?.id])
        await addAgain(twin, to: manager)
        XCTAssertEqual(twinFive()?.isFavorite, true)
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [firstFive.id, twinFive()?.id])
        await manager.toggleFavorite(try XCTUnwrap(twinFive()))
        XCTAssertEqual(copy()?.isFavorite, false)
        await assertFavorites([firstFive.id])
    }

    /// Starred with its source account gone, the source's ID is saved, as on Android: deleting the copy,
    /// before or after the account is added again, leaves the source starred.
    func testACopyStarredWhileItsSourceIsGoneKeepsTheSourcesStarWithoutTheCopy() async throws {
        for deleteCopyFirst in [false, true] {
            await clear()
            let (manager, twin, copy, _) = try await copyOfTwinFive()
            let firstFive = try XCTUnwrap(five(of: first)(manager))
            await delete(twin, from: manager)
            await manager.toggleFavorite(try XCTUnwrap(copy()))
            var restarted = manager
            if deleteCopyFirst {
                playlists = []
                restarted = await load(manager.providers)
            }
            await addAgain(twin, to: restarted)
            if !deleteCopyFirst {
                playlists = []
                restarted = await load(restarted.providers)
            }
            let twinFive = restarted.channels.first { $0.providerID != nil && $0.providerID != first.id && $0.sourceID == "5" }
            XCTAssertEqual(twinFive?.isFavorite, true, "copy deleted first: \(deleteCopyFirst)")
            XCTAssertEqual(restarted.favoriteChannels.map(\.id), [firstFive.id, twinFive?.id])
        }
    }

    /// The copy stands for its gone source: another account's channel with its address is its own row (#116).
    func testACopyStandingForItsGoneSourceKeepsToItsAccount() async throws {
        let (manager, twin, copy, _) = try await copyOfTwinFive()
        let firstFive = try XCTUnwrap(five(of: first)(manager))
        await manager.toggleFavorite(firstFive)
        await delete(twin, from: manager)
        await manager.toggleFavorite(try XCTUnwrap(copy()))
        await manager.toggleFavorite(try XCTUnwrap(five(of: first)(manager)))
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [copy()?.id, firstFive.id])
        await manager.toggleFavorite(try XCTUnwrap(five(of: first)(manager)))
        XCTAssertEqual(copy()?.isFavorite, true)
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [copy()?.id])
    }

    /// Saved data with both the copy and its source starred is one row, and one tap removes both.
    func testACopyAndItsSourceBothStarredBeforeAreOneFavourite() async throws {
        let twin = Provider(name: "Again", type: first.type)
        servers = [first.id: channels("one", 1, 5), twin.id: channels("one", 1, 5)]
        let (manager, copy) = try await starCopy(of: five(of: twin), [first, twin])
        let firstFive = try XCTUnwrap(five(of: first)(manager))
        let twinFive = try XCTUnwrap(five(of: twin)(manager))
        await assertFavorites([firstFive.id, twinFive.id, copy.id])
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [firstFive.id, twinFive.id])
        XCTAssertEqual(copy.isFavorite, true)
        await manager.toggleFavorite(copy)
        await assertFavorites([firstFive.id])
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [firstFive.id])
        XCTAssertEqual(five(of: twin)(manager)?.isFavorite, false)
    }

    /// Only the copy starred, before: its source shows starred too, as one favourite.
    func testAnOlderStarOnlyOnTheCopyStarsItsSource() async throws {
        let (before, _, copy, _) = try await copyOfTwinFive()
        let firstFive = try XCTUnwrap(five(of: first)(before))
        try await persistence.save([firstFive.id, try XCTUnwrap(copy()).id], to: Keys.favorites)
        let manager = await load(before.providers)
        let twinFive = manager.channels.first { $0.providerID != nil && $0.providerID != first.id && $0.sourceID == "5" }
        XCTAssertEqual(twinFive?.isFavorite, true)
        await manager.toggleFavorite(try XCTUnwrap(twinFive))
        await assertFavorites([firstFive.id])
    }

    /// A copy saved without its channel is its own row, as on Android (beads_mobilemusic-m51g):
    /// never merged by address, and un-starring a channel with its address leaves it.
    func testAPlaylistCopyWithoutItsChannelIsItsOwnRow() async throws {
        let twin = Provider(name: "Again", type: first.type)
        servers = [first.id: channels("one", 1, 5), twin.id: channels("one", 1, 5)]
        let (manager, copy) = try await starCopy(of: five(of: twin), recordSource: false, [first, twin])
        let twinFive = try XCTUnwrap(five(of: twin)(manager))
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [try XCTUnwrap(five(of: first)(manager)).id, twinFive.id, copy.id])
        await manager.toggleFavorite(try XCTUnwrap(five(of: first)(manager)))
        await assertFavorites([twinFive.id, copy.id])
        XCTAssertEqual(manager.favoriteChannels.map(\.id), [twinFive.id, copy.id])
    }

    /// Two copies of one stream saved without their channel are two rows; un-starring one leaves the other.
    func testTwoPlaylistCopiesOfOneStreamAreTwoRows() async throws {
        servers = [first.id: channels("one", 1, 5)]
        let entries = (1...2).map { _ in CustomPlaylistEntry(name: "My five", streamURL: Self.url("one/5")) }
        playlists = [CustomPlaylist(name: "Mine", groups: [CustomPlaylistGroup(name: "Mine", entries: entries)])]
        let ids = entries.map(\.id.uuidString)
        for useOffsets in [false, true] {
            try await persistence.save(ids, to: Keys.favorites)
            let manager = await load([first])
            XCTAssertEqual(manager.favoriteChannels.map(\.id), ids)
            if useOffsets {
                manager.removeFavorite(at: IndexSet(integer: 0))
                try await Task.sleep(nanoseconds: 50_000_000) // the unawaited save
            } else {
                await manager.toggleFavorite(try XCTUnwrap(manager.favoriteChannels.first))
            }
            await assertFavorites([ids[1]])
            XCTAssertEqual(manager.favoriteChannels.map(\.id), [ids[1]])
            XCTAssertEqual(manager.channels.filter(\.isFavorite).map(\.id), [ids[1]])
        }
    }

    func testAnEntrySavedWithoutItsChannelStillReads() throws {
        let json = #"{"id":"\#(UUID().uuidString)","name":"Five","streamURL":"http://example.com/one/5"}"#
        let entry = try JSONDecoder().decode(CustomPlaylistEntry.self, from: Data(json.utf8))
        XCTAssertNil(entry.sourceChannelID)
    }

    /// Invariant 4 of beads_mobilemusic-00um: an edit never swaps the account's scope, also to the
    /// login of a deleted account or of another account.
    func testAnEditedAccountKeepsItsOwnFavourites() async throws {
        let gone = Provider(name: "Gone", type: Self.xtream("three"))
        servers = [first.id: channels("one", 1, 5), second.id: channels("two", 1, 5), gone.id: channels("three", 1, 5)]
        let (manager, model) = try await starFive(of: first, [first, second, gone])
        await manager.toggleFavorite(try XCTUnwrap(manager.channels.first { $0.providerID == gone.id && $0.sourceID == "1" }))
        await delete(gone, from: manager)
        for login in ["three", "two"] {
            var edited = try XCTUnwrap(manager.providers.first { $0.id == first.id })
            edited.type = Self.xtream(login)
            servers[first.id] = channels(login, 1, 5)
            let updated = await manager.updateProvider(edited)
            XCTAssertTrue(updated)
            assertFive(is: "\(login) 5", manager, model)
            XCTAssertEqual(manager.favoriteChannels.map(\.providerID), [first.id], login)
        }
    }

    func testTheSameStreamInAnotherGroupIsNoCopy() async {
        let other = [channel("1", "x", address: "one/1", group: "Other")]
        servers = [first.id: channels("one", 1), second.id: other]
        let manager = await load([first, second])
        XCTAssertEqual(manager.channels.map(\.group), ["G", "Other"])
    }

    func testRepeatedGuideIDsInOnePlaylistAllShow() async {
        let playlist = M3UParser.parse(content: """
        #EXTM3U
        #EXTINF:-1 tvg-id="x" group-title="A",One
        http://example.com/1
        #EXTINF:-1 tvg-id="x" group-title="B",One
        http://example.com/1
        """)
        servers = [first.id: playlist, second.id: playlist]
        let manager = await load([first, second])
        // Each account's are listed, also when two send the same (beads_mobilemusic-00um).
        XCTAssertEqual(manager.channels.map(\.sourceID), ["x", "x#2", "x", "x#2"])
        XCTAssertEqual(manager.channels.prefix(2).map(\.id), ["x", "x#2"])
    }

    // MARK: - Saved data

    /// IDs saved by an older version show as that version showed them, and are never rewritten.
    func testOlderSavedDataIsReadAsBeforeAndNeverRewritten() async throws {
        try await persistence.save(["7", "1", "gone", "8"], to: Keys.favorites)
        servers = [first.id: channels("one", 1), second.id: channels("two", 1, 7, 8)]
        LastPlayedItem.channel(id: "1", providerName: "Second").save()
        for _ in 0..<2 {
            let manager = await load([first, second])
            XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7", "one 1", "two 8"])
            XCTAssertEqual(manager.channel(savedAs: "1", account: "Second")?.name, "two 1")
            await assertFavorites(["7", "1", "gone", "8"])
            XCTAssertEqual(LastPlayedItem.load(), .channel(id: "1", providerName: "Second"))
        }
        let folder = await persistence.baseDirectoryURL()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("favorites") }, [Keys.favorites])
    }

    /// Point 1 of the review: at the first load after the update every account loads, but the
    /// first one lacks the channel for the moment. The older favourite, startup channel and
    /// CarPlay station show the other account's channel meanwhile, as before the update, and
    /// the first account's again once it has it: nothing is rewritten for good.
    func testAnOlderFavouriteIsNeverRewrittenToAnotherAccount() async throws {
        try await persistence.save(["5"], to: Keys.favorites)
        try await persistence.save(settings(startup: "5", station: "5", "First"), to: settingsFile)
        servers = [first.id: channels("one", 1), second.id: channels("two", 1, 5)]
        let manager = await load([first, second])
        let model = settingsModel(manager)
        await model.loadSettings()
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 5"])
        XCTAssertEqual(model.settings.startupStreamID.flatMap(manager.channel(savedAs:))?.name, "two 5")

        servers[first.id] = channels("one", 1, 5)
        await manager.loadChannels()
        await model.loadSettings()
        assertFive(is: "one 5", manager, model)
        await assertFavorites(["5"])
        let saved: AppSettings = try await persistence.load(from: settingsFile)
        XCTAssertEqual(saved.startupStreamID, "5")
        XCTAssertEqual(saved.carPlayReconnectSpecificChannel?.channelID, "5")
        let restarted = await load([first, second])
        XCTAssertEqual(restarted.favoriteChannels.map(\.name), ["one 5"])
    }

    func testFavouritesShowWhileAnAccountIsOffOrFailing() async throws {
        try await persistence.save(["7"], to: Keys.favorites)
        var third = Provider(name: "Third", type: Self.xtream("three"))
        third.isEnabled = false
        servers = [first.id: channels("one", 1), second.id: channels("two", 1, 7), third.id: channels("three", 9)]
        let manager = await load([first, second, third])
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7"])
        XCTAssertEqual(manager.channel(savedAs: "7")?.name, "two 7")
        await assertFavorites(["7"])

        // The star can be taken away and put back.
        let seven = try XCTUnwrap(manager.channels.last)
        await manager.toggleFavorite(seven)
        XCTAssertTrue(manager.favoriteChannels.isEmpty)
        XCTAssertEqual(manager.channels.last?.isFavorite, false)
        await assertFavorites([])
        await manager.toggleFavorite(seven)
        await assertFavorites([seven.id])
    }

    func testFavouritesShowWhileTheFirstAccountFailsAtTheFirstLaunch() async throws {
        try await persistence.save(["7", "1"], to: Keys.favorites)
        servers = [first.id: nil, second.id: channels("two", 1, 7)]
        let manager = await load([first, second])
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7", "two 1"]) // as the old version shows them
        await assertFavorites(["7", "1"])

        servers[first.id] = channels("one", 1)
        await manager.loadChannels()
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7", "one 1"])
        await assertFavorites(["7", "1"])
    }

    /// The first account was dead since the update, so the favourites can't be told apart.
    func testDeletingAFirstAccountThatNeverLoaded() async throws {
        try await persistence.save(["1"], to: Keys.favorites)
        servers = [first.id: nil, second.id: channels("two", 1)]
        _ = await load([first, second])
        let manager = await load([second])
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 1"])
        await assertFavorites(["1"])
    }

    func testAnOlderIDInTwoOtherAccounts() async throws {
        try await persistence.save(["7"], to: Keys.favorites)
        let third = Provider(name: "Third", type: Self.xtream("three"))
        servers = [first.id: channels("one", 1), second.id: channels("two", 7), third.id: channels("three", 7)]
        let manager = await load([first, second, third])
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7"])
        await assertFavorites(["7"])
    }

    // MARK: - Files that can't be used, as in UnreadableFilesTests

    /// The record notes which IDs an older version saved, so it waits for them.
    func testTheRecordWaitsUntilTheFavouritesCanBeRead() async throws {
        try await persistence.save(["7"], to: Keys.favorites)
        try await setReadable(false, Keys.favorites)
        servers = [first.id: channels("one", 1), second.id: channels("two", 7)]
        let manager = await load([first, second])
        let made = await persistence.fileExists(recordFile)
        XCTAssertFalse(made)
        try await setReadable(true, Keys.favorites)
        await manager.loadChannels()
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 7"])
        await assertFavorites(["7"])
    }

    func testDamagedFavouritesAreLeftAlone() async throws {
        let garbage = Data("not json".utf8)
        let file = await persistence.baseDirectoryURL().appendingPathComponent(Keys.favorites)
        try garbage.write(to: file)
        servers = [first.id: channels("one", 1), second.id: channels("two", 7)]
        _ = await load([first, second])
        XCTAssertEqual(try Data(contentsOf: file), garbage)
    }

    /// Point 3 of the review. A damaged record is kept as a copy, as other damaged files are
    /// since PR #53. Its scopes can't be known, so only the account noted by its ID keeps the
    /// IDs without one: its favourites stay, the others hide, nothing moves.
    func testADamagedRecordIsKeptAndMovesNothing() async throws {
        servers = [first.id: channels("one", 1, 5), second.id: channels("two", 1, 5)]
        let (manager, _) = try await starFive(of: first, [first, second])
        let fiveOfSecond = try XCTUnwrap(manager.channels.first { $0.name == "two 5" })
        await manager.toggleFavorite(fiveOfSecond)
        let saved = await favorites()
        let folder = await persistence.baseDirectoryURL()
        let garbage = Data("not json".utf8)

        try garbage.write(to: folder.appendingPathComponent(recordFile))
        let both = await load([first, second])
        XCTAssertEqual(both.favoriteChannels.map(\.name), ["one 5"])
        XCTAssertFalse(both.channels.contains { $0.name == "two 5" && $0.id == fiveOfSecond.id })
        let copies = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".unreadable") }
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(try copies.first.map { try Data(contentsOf: folder.appendingPathComponent($0)) }, garbage)
        await assertFavorites(saved)

        // Without the first account, nothing may take its IDs.
        await clear()
        let (other, _) = try await starFive(of: first, [first, second])
        await delete(first, from: other)
        try garbage.write(to: folder.appendingPathComponent(recordFile))
        let alone = await load([second])
        XCTAssertTrue(alone.favoriteChannels.isEmpty)
        XCTAssertNotEqual(alone.channels.first?.id, "1")
    }

    /// Point 5 of the review: the record stays on this device.
    func testTheRecordIsNotBackedUp() async throws {
        servers = [first.id: channels("one", 1), second.id: channels("two", 1)]
        _ = await load([first, second])
        let url = await persistence.baseDirectoryURL().appendingPathComponent(recordFile)
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    /// A backup brings back the favourites and the accounts, but not the record.
    func testAfterARestoreWithoutTheRecordNothingMoves() async throws {
        servers = [first.id: channels("one", 1, 5), second.id: channels("two", 1, 5)]
        let (manager, model) = try await starFive(of: first, [first, second])
        let folder = await persistence.baseDirectoryURL()
        let saved = await favorites()

        // Both accounts come back: the first one's favourites show, nothing moves.
        try FileManager.default.removeItem(at: folder.appendingPathComponent(recordFile))
        let restored = await load([first, second])
        assertFive(is: "one 5", restored, model)
        XCTAssertNotNil(restored.channels.last.flatMap { Channel.scope(ofSaved: $0.id) })

        // The first account was deleted before the backup: its favourites stay hidden.
        await delete(first, from: manager)
        try FileManager.default.removeItem(at: folder.appendingPathComponent(recordFile))
        let withoutFirst = await load([second])
        XCTAssertNil(withoutFirst.channels.first { $0.id == "5" })
        assertFive(is: nil, withoutFirst, model)
        await assertFavorites(saved)
    }

    /// A backup restored, or a new phone: the record is gone, the account is the same. Its
    /// favourites show, also when its host was edited on another device meanwhile (F3).
    func testAfterARestoreTheAccountKeepsItsFavourites() async throws {
        for isEditedElsewhere in [false, true] {
            await clear()
            servers = [first.id: channels("one", 1, 5)]
            let (_, model) = try await starFive(of: first, [first])
            let folder = await persistence.baseDirectoryURL()
            try FileManager.default.removeItem(at: folder.appendingPathComponent(recordFile))
            var account = first
            if isEditedElsewhere {
                account.type = .xtreamCodes(host: Self.url("moved/"), username: "one", password: "p")
                servers[first.id] = channels("moved", 1, 5)
            }
            let restored = await load([account])
            assertFive(is: isEditedElsewhere ? "moved 5" : "one 5", restored, model)
        }
    }

    /// Fix 1 of the third review: a load before the first unlock read no owner and no record, so
    /// the next one, with the owner readable, replaces the record. A star then must not read the
    /// owner's saved IDs as older ones, which another account's channel could show.
    func testAStarAfterARestoreFirstReadWhileLockedNeverMovesTheOwnersFavourites() async throws {
        try await persistence.save(["5"], to: Keys.favorites)
        try await setReadable(false, Keys.favorites)
        servers = [first.id: channels("one", 1, 5), second.id: channels("two", 1, 5)]
        let manager = await load([first, second])
        try await setReadable(true, Keys.favorites)
        ChannelIDRecord.defaults.set(first.id.uuidString, forKey: ChannelIDRecord.ownerKey)
        await manager.loadChannels()
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["one 5"])

        await manager.toggleFavorite(try XCTUnwrap(manager.channels.first { $0.name == "two 1" }))
        servers[first.id] = channels("one", 1)
        await manager.loadChannels()
        XCTAssertNil(manager.channel(savedAs: "5"))
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 1"])
    }

    /// F2 of the second review: a favourite saved before the update never opens the channel of
    /// a login that wasn't there then, also after the old account is deleted.
    func testAnOlderFavouriteNeverOpensANewProvidersChannel() async throws {
        try await persistence.save(["5"], to: Keys.favorites)
        try await persistence.save(settings(startup: "5", station: "5", "First"), to: settingsFile)
        servers = [first.id: channels("one", 1, 5)]
        let manager = await load([first])
        let model = settingsModel(manager)
        await model.loadSettings()
        assertFive(is: "one 5", manager, model)

        await delete(first, from: manager)
        let other = Provider(name: "First", type: second.type)
        servers[other.id] = channels("two", 1, 5)
        let added = await manager.addProvider(other, enableAllGroups: true)
        XCTAssertTrue(added)
        XCTAssertEqual(manager.channels.map(\.name), ["two 1", "two 5"])
        assertFive(is: nil, manager, model)
        let restarted = await load(manager.providers)
        XCTAssertTrue(restarted.favoriteChannels.isEmpty)

        await addAgain(first, to: manager)
        assertFive(is: "one 5", manager, model)
        await assertFavorites(["5"])
    }

    /// F3 of the second review, as on Android: an account whose server or user name is edited
    /// keeps its favourites, startup channel and CarPlay station.
    func testEditingAnAccountsLoginKeepsItsSavedChannels() async throws {
        for account in [first, second] {
            await clear()
            servers = [first.id: channels("one", 1, 5), second.id: channels("two", 1, 5)]
            let (manager, model) = try await starFive(of: account, [first, second])
            let saved = await favorites()
            var edited = account
            edited.type = Self.xtream("three")
            servers[account.id] = channels("three", 1, 5)
            let updated = await manager.updateProvider(edited)
            XCTAssertTrue(updated)
            assertFive(is: "three 5", manager, model)
            let restarted = await load(manager.providers)
            assertFive(is: "three 5", restarted, model)
            await assertFavorites(saved)

            // The old login added again is another account now: it doesn't take them back.
            let old = Provider(name: "Old", type: account.type)
            servers[old.id] = channels("old", 1, 5)
            let added = await restarted.addProvider(old, enableAllGroups: true)
            XCTAssertTrue(added)
            assertFive(is: "three 5", restarted, model)
        }
    }

    /// Point 4 of the review: an account the record doesn't know gets no IDs at all.
    func testAnAccountMissingFromTheRecordGetsNoIDs() {
        var record = ChannelIDRecord()
        record.update(with: [first])
        XCTAssertEqual(record.idPrefix(of: first), "")
        XCTAssertNil(record.idPrefix(of: second))
    }

    // MARK: - Startup channel and CarPlay station

    func testOlderStartupChannelAndCarPlayStationResolveAsBefore() async throws {
        try await persistence.save(settings(startup: "7", station: "1", "Second"), to: settingsFile)
        servers = [first.id: channels("one", 1), second.id: channels("two", 1, 7), UUID(): nil]
        let manager = await load([first, second, Provider(name: "Off", type: Self.xtream("off"), isEnabled: false)])
        XCTAssertEqual(manager.channel(savedAs: "7")?.name, "two 7")
        XCTAssertEqual(manager.channel(savedAs: "1")?.name, "one 1")
        XCTAssertEqual(manager.channel(savedAs: "1", account: "First")?.name, "one 1")
        XCTAssertEqual(manager.channel(savedAs: "1", account: "Second")?.name, "two 1")
        XCTAssertNil(manager.channel(savedAs: "7", account: "First"))
        XCTAssertNil(manager.channel(savedAs: "1", account: "Renamed"))
        let scoped = try XCTUnwrap(manager.channels.first { $0.name == "two 1" }?.id)
        XCTAssertEqual(manager.channel(savedAs: scoped, account: "Renamed")?.name, "two 1")
    }

    func testTwoAccountsWithTheSameName() async throws {
        try await persistence.save(settings(startup: "7", station: "7", "First"), to: settingsFile)
        let same = Provider(name: "First", type: Self.xtream("two"))
        servers = [first.id: channels("one", 1), same.id: channels("two", 1, 7)]
        LastPlayedItem.channel(id: "1", providerName: "First").save()
        let manager = await load([first, same])
        XCTAssertEqual(manager.channel(savedAs: "1", account: "First")?.name, "one 1")
        XCTAssertEqual(manager.channel(savedAs: "7", account: "First")?.name, "two 7")
        XCTAssertEqual(LastPlayedItem.load(), .channel(id: "1", providerName: "First"))
    }

    func testDeleteAllMyDataRemovesTheRecord() async throws {
        #if os(iOS)
        servers = [first.id: channels("one", 1)]
        let manager = await load([first])
        XCTAssertNotNil(ChannelIDRecord.defaults.object(forKey: ChannelIDRecord.ownerKey))
        await DataDeletionService.deleteAllData(settingsViewModel: settingsModel(manager), providerManager: manager)
        let exists = await persistence.fileExists(recordFile)
        XCTAssertFalse(exists)
        XCTAssertNil(ChannelIDRecord.defaults.object(forKey: ChannelIDRecord.ownerKey))
        #endif
    }

    // MARK: - Changes during a session

    /// A, B and their channels 1 and 5; 5 of A is a favourite, the startup channel and the CarPlay station.
    private func starFive(of account: Provider, _ accounts: [Provider]) async throws -> (ProviderManager, SettingsViewModel) {
        let manager = await load(accounts)
        let model = settingsModel(manager)
        await model.loadSettings()
        let five = try XCTUnwrap(manager.channels.first { $0.providerID == account.id && $0.sourceID == "5" })
        await manager.toggleFavorite(five)
        await model.updateStartupStream(five.id)
        await model.updateCarPlayReconnectSpecificChannel(.init(channelID: five.id, providerName: account.name))
        assertFive(is: five.name, manager, model)
        return (manager, model)
    }

    /// nil: none of the three shows a channel.
    private func assertFive(is name: String?, _ manager: ProviderManager, _ model: SettingsViewModel, line: UInt = #line) {
        XCTAssertEqual(manager.favoriteChannels.map(\.name), name.map { [$0] } ?? [], "favourites", line: line)
        XCTAssertEqual(model.settings.startupStreamID.flatMap(manager.channel(savedAs:))?.name, name, "startup", line: line)
        let station = model.settings.carPlayReconnectSpecificChannel
        XCTAssertEqual(station.flatMap { manager.channel(savedAs: $0.channelID, account: $0.providerName) }?.name, name, "station", line: line)
    }

    private func delete(_ account: Provider, from manager: ProviderManager) async {
        let deleted = await manager.deleteProvider(account)
        XCTAssertTrue(deleted)
        await manager.loadChannels()
    }

    /// `account` as someone types it in again.
    private func addAgain(_ account: Provider, to manager: ProviderManager, as type: Provider.ProviderType? = nil) async {
        let again = Provider(name: account.name, type: type ?? account.type)
        servers[again.id] = servers[account.id]
        let added = await manager.addProvider(again, enableAllGroups: true)
        XCTAssertTrue(added, manager.error ?? "")
    }

    /// Both accounts have the same name, so the CarPlay station's doesn't tell them apart.
    func testAChannelPickedInThisSessionNeverBecomesAnotherAccounts() async throws {
        let other = Provider(name: first.name, type: second.type)
        let changes: [(String, (ProviderManager) async -> Void)] = [
            ("deleted", { await self.delete(self.first, from: $0) }),
            ("dropped", { self.servers[self.first.id] = self.channels("one", 1); await $0.loadChannels() }),
            ("off", { await $0.toggleProviderEnabled(self.first) })
        ]
        for (name, change) in changes {
            await clear()
            servers = [first.id: channels("one", 1, 5), other.id: channels("two", 1, 5)]
            let (manager, model) = try await starFive(of: first, [first, other])
            await change(manager)
            XCTAssertTrue(manager.channels.contains { $0.name == "two 5" }, name)
            assertFive(is: nil, manager, model)
            await assertFavorites(["5"])
            // Also after a restart.
            let restarted = await load(manager.providers)
            XCTAssertTrue(restarted.favoriteChannels.isEmpty, name)
            await assertFavorites(["5"])
        }
    }

    func testAnAccountDeletedAndAddedAgainGetsItsChannelsBack() async throws {
        for (name, account, accounts) in [("first", first, [first, second]), ("second", second, [first, second]), ("only", first, [first])] {
            for password in ["p", "new"] {
                await clear()
                servers = [first.id: channels("one", 1, 5), second.id: channels("two", 1, 5)]
                let (manager, model) = try await starFive(of: account, accounts)
                let saved = await favorites()
                await delete(account, from: manager)
                assertFive(is: nil, manager, model)
                await addAgain(account, to: manager, as: Self.xtream(account.id == first.id ? "one" : "two", password: password))
                assertFive(is: account.id == first.id ? "one 5" : "two 5", manager, model)
                XCTAssertEqual(manager.channels.count, accounts.count * 2, name)
                await assertFavorites(saved)
            }
        }
    }

    func testBothAccountsDeletedAndAddedAgainInAnotherOrder() async throws {
        servers = [first.id: channels("one", 1, 5), second.id: channels("two", 1, 5)]
        let manager = await load([first, second])
        for channel in manager.channels.reversed() { await manager.toggleFavorite(channel) }
        for account in [first, second] { await delete(account, from: manager) }
        for account in [second, first] { await addAgain(account, to: manager) }
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["two 5", "two 1", "one 5", "one 1"])
    }

    /// M3U: another password in the address is the same account, another user is not.
    func testAnM3UAccountAddedAgain() async throws {
        func playlist(_ user: String, _ password: String) -> Provider.ProviderType {
            .m3u(url: Self.url("get.php?username=\(user)&password=\(password)&type=m3u"), epgURL: nil)
        }
        let account = Provider(name: "List", type: playlist("u", "p"))
        servers = [first.id: channels("one", 1, 5), account.id: channels("list", 1, 5)]
        let (manager, model) = try await starFive(of: account, [first, account])
        await delete(account, from: manager)
        await addAgain(account, to: manager, as: playlist("someone", "p"))
        assertFive(is: nil, manager, model)
        await addAgain(account, to: manager, as: playlist("u", "new"))
        assertFive(is: "list 5", manager, model)
    }

    // MARK: - Accounts added twice

    func testDeletingOneOfTwoIdenticalAccounts() async throws {
        let firstTwin = Provider(name: "Again", type: first.type)
        let secondTwin = Provider(name: "Again", type: second.type)
        // The star is on the first account in the list with the deleted one's login.
        let cases: [(String, Provider, [Provider], String?)] = [
            ("starred one", first, [first, firstTwin], nil),
            ("the twin", firstTwin, [first, firstTwin], "one 5"),
            ("starred one, another account before the twin", first, [first, second, firstTwin], nil),
            ("starred one of the second", second, [first, second, secondTwin], nil),
            ("the second, its twin starred", second, [first, secondTwin, second], "two 5")
        ]
        for (name, deleted, accounts, five) in cases {
            for isDuringALoad in [false, true] {
                await clear()
                servers = [first, firstTwin].reduce(into: [:]) { $0[$1.id] = channels("one", 1, 5) }
                for account in [second, secondTwin] { servers[account.id] = channels("two", 1, 5) }
                let shown = try XCTUnwrap(accounts.first { $0.type == deleted.type })
                let (manager, model) = try await starFive(of: shown, accounts)
                if isDuringALoad {
                    duringLoad = { _ = await manager.deleteProvider(deleted) }
                    await manager.loadChannels()
                    XCTAssertEqual(manager.providers.count, accounts.count - 1, name)
                } else {
                    await delete(deleted, from: manager)
                }
                assertFive(is: five, manager, model)
                let restarted = await load(manager.providers)
                assertFive(is: five, restarted, model)
            }
        }
    }

    /// The second account became the same as the first by editing it. Its own scope stays, so
    /// the first one's favourites go with the first one (beads_mobilemusic-00um).
    func testDeletingAnAccountAnotherOneWasChangedTo() async throws {
        servers = [first.id: channels("one", 1, 5), second.id: channels("two", 1, 5)]
        let (manager, model) = try await starFive(of: first, [first, second])
        var edited = second
        edited.type = first.type
        servers[second.id] = channels("one", 1, 5)
        let updated = await manager.updateProvider(edited)
        XCTAssertTrue(updated)
        await delete(first, from: manager)
        assertFive(is: nil, manager, model)
    }

    func testChangingOneOfTwoIdenticalAccountsKeepsAllChannels() async throws {
        let twin = Provider(name: "Again", type: first.type)
        servers = [first.id: channels("one", 1, 5), twin.id: channels("one", 1, 5)]
        let (manager, model) = try await starFive(of: first, [first, twin])
        var edited = first
        edited.type = Self.xtream("other")
        servers[first.id] = channels("other", 1, 5)
        let updated = await manager.updateProvider(edited)
        XCTAssertTrue(updated)
        XCTAssertEqual(manager.channels.map(\.name), ["other 1", "other 5", "one 1", "one 5"])
        // The edited account keeps its own favourites (beads_mobilemusic-00um).
        assertFive(is: "other 5", manager, model)
        XCTAssertEqual(manager.favoriteChannels.map(\.providerID), [first.id])
    }

    // MARK: - Taps at a bad moment

    func testAStarTappedDuringALoad() async throws {
        servers = [first.id: channels("one", 1, 5), second.id: channels("two", 1, 5)]
        let manager = await load([first, second])
        let five = try XCTUnwrap(manager.channels.first { $0.id == "5" })
        servers[first.id] = channels("one", 1) // dropped by the load that is running
        duringLoad = { await manager.toggleFavorite(five) }
        await manager.loadChannels()
        XCTAssertTrue(manager.favoriteChannels.isEmpty)
        await assertFavorites(["5"])
        servers[first.id] = channels("one", 1, 5)
        await manager.loadChannels()
        XCTAssertEqual(manager.favoriteChannels.map(\.name), ["one 5"])
    }

    /// Without the record it isn't known whose channel an ID without an account is.
    func testNoChannelIsPickedWhileTheRecordIsLocked() async throws {
        servers = [first.id: channels("one", 1, 5), second.id: channels("two", 1, 5)]
        _ = await load([first, second])
        try await setReadable(false, recordFile)
        let manager = await load([first, second])
        let model = settingsModel(manager)
        await model.loadSettings()
        let five = try XCTUnwrap(manager.channels.first { $0.name == "one 5" })
        await manager.toggleFavorite(five)
        await model.updateStartupStream(five.id)
        XCTAssertNotNil(manager.refusedChange)
        XCTAssertNotNil(model.refusedChange)
        XCTAssertNil(model.settings.startupStreamID)
        XCTAssertTrue(manager.favoriteChannels.isEmpty)
        try await setReadable(true, recordFile)
        await manager.loadChannels()
        await manager.toggleFavorite(try XCTUnwrap(manager.channels.first { $0.name == "one 5" }))
        await assertFavorites(["5"])
    }

    // MARK: - What is remembered

    func testTheRecordHoldsNoLoginOrAddress() async throws {
        let xtream = Provider(name: "My TV", type: .xtreamCodes(host: Self.url("panel"), username: "someuser", password: "secret"))
        let list = Provider(name: "List", type: .m3u(url: URL(string: "http://who:hidden@host.tv/a?username=someuser&password=secret")!, epgURL: nil))
        servers = [xtream.id: channels("one", 1), list.id: channels("two", 1)]
        let manager = await load([xtream, list])
        await delete(xtream, from: manager)
        let file = await persistence.baseDirectoryURL().appendingPathComponent(recordFile)
        let text = try String(contentsOf: file, encoding: .utf8).lowercased()
        for secret in ["example", "panel", "someuser", "secret", "who", "hidden", "host.tv", "my tv"] {
            XCTAssertFalse(text.contains(secret), secret)
        }
    }

    func testDeleteAllMyDataDuringALoadLeavesNoRecord() async throws {
        #if os(iOS)
        servers = [first.id: channels("one", 1, 5), second.id: channels("two", 1, 5)]
        let (manager, model) = try await starFive(of: first, [first, second])
        let third = Provider(name: "Third", type: Self.xtream("three"))
        servers[third.id] = channels("three", 1)
        manager.providers.append(third)
        duringLoad = { await DataDeletionService.deleteAllData(settingsViewModel: model, providerManager: manager) }
        await manager.loadChannels()
        let exists = await persistence.fileExists(recordFile)
        XCTAssertFalse(exists)
        XCTAssertEqual(model.settings.startupStreamID, nil)
        #endif
    }

    // MARK: - Size

    func testLargePlaylists() async throws {
        let favorites = (0..<500).map { String($0 * 40 + 20_000) }
        try await persistence.save(favorites, to: Keys.favorites)
        servers = [first.id: (0..<20_000).map { channel(String($0), "one", address: "one/\($0)") },
                   second.id: (0..<40_000).map { channel(String($0), "two", address: "two/\($0)") }]
        let start = Date()
        let manager = await load([first, second])
        XCTAssertLessThan(Date().timeIntervalSince(start), 20) // about 0.3 s; quadratic work takes minutes
        XCTAssertEqual(manager.channels.count, 60_000)
        XCTAssertEqual(manager.favoriteChannels.count, 500)
        await assertFavorites(favorites)
    }

    // MARK: - The reviewer's fuzz property

    /// Random adds, deletes, edits, stars and restarts. Two accounts never share a scope, also
    /// with one login (beads_mobilemusic-00um). A star stays with its account through edits of
    /// its server or user name, shows no other account's channel, and shows while its scope's
    /// account is there.
    func testTwoAccountsNeverShareIDsAndAStarNeverMoves() async throws {
        var random = SplitMix(seed: 55)
        for run in 0..<40 {
            await clear()
            servers = [:]
            var manager = await load([])
            var model = ScopeModel()
            var starScope: [String: Int] = [:] // saved ID → scope in `model`
            var steps: [String] = []
            // Apart from the model: stars on each account.
            var starsOn: [UUID: Set<String>] = [:]
            for _ in 0..<9 {
                let login = ["a", "b", "c"][random.next(3)]
                let account = manager.providers.isEmpty ? nil : manager.providers[random.next(manager.providers.count)]
                switch random.next(7) {
                case 0, 1:
                    let added = Provider(name: "n", type: Self.xtream(login))
                    servers[added.id] = channels(login, 1, 5)
                    _ = await manager.addProvider(added, enableAllGroups: true)
                    steps.append("add \(login)")
                case 2:
                    guard let account else { continue }
                    await delete(account, from: manager)
                    steps.append("delete \(Self.login(account))")
                case 3:
                    guard var edited = account else { continue }
                    steps.append("edit \(Self.login(edited))->\(login)")
                    edited.type = Self.xtream(login)
                    servers[edited.id] = channels(login, 1, 5)
                    _ = await manager.updateProvider(edited)
                case 4:
                    let unstarred = manager.channels.filter { !$0.isFavorite }
                    guard !unstarred.isEmpty else { continue }
                    let channel = unstarred[random.next(unstarred.count)]
                    await manager.toggleFavorite(channel)
                    if await favorites().contains(channel.id), let account = channel.providerID {
                        starScope[channel.id] = model.held[account]
                        starsOn[account, default: []].insert(channel.id)
                    }
                    steps.append("star \(channel.name)")
                case 5:
                    manager = await load(manager.providers)
                    steps.append("restart")
                default:
                    // A backup restored without the record: only the plain IDs' account keeps its stars.
                    let folder = await persistence.baseDirectoryURL()
                    try? FileManager.default.removeItem(at: folder.appendingPathComponent(recordFile))
                    manager = await load(manager.providers)
                    model.restore()
                    starsOn = starsOn.mapValues { $0.filter { Channel.scope(ofSaved: $0) == nil } }
                    steps.append("restore")
                }
                model.update(manager.providers.map { ($0.id, Self.login($0)) })
                starsOn = starsOn.filter { id, _ in manager.providers.contains { $0.id == id } }
                let context = "run \(run): \(steps)"
                var accountOfScope: [String: UUID?] = [:]
                for channel in manager.channels {
                    let scope = String(channel.id.dropLast(channel.sourceID.count))
                    let known = accountOfScope.updateValue(channel.providerID, forKey: scope)
                    XCTAssertTrue(known == nil || known == channel.providerID, context)
                }
                for (id, scope) in starScope {
                    let holder = model.held.first { $0.value == scope }?.key
                    let shown = manager.channel(savedAs: id)
                    if let shown { XCTAssertEqual(shown.providerID, holder, "\(context) \(id)") }
                    if let holder { XCTAssertNotNil(shown, "\(context) \(id) on \(holder)") }
                }
                // A star on an account shows its channel while the account is there.
                for account in manager.providers {
                    for id in starsOn[account.id] ?? [] {
                        XCTAssertEqual(manager.channel(savedAs: id)?.providerID, account.id, "\(context) \(id) on \(account.id)")
                    }
                }
                for shown in manager.favoriteChannels {
                    let isStarred = starScope.keys.contains { manager.channel(savedAs: $0)?.id == shown.id }
                    XCTAssertTrue(isStarred, context)
                }
            }
        }
    }

    /// What the rules say about scopes, written out apart from the app's code.
    private struct ScopeModel {
        var held: [UUID: Int] = [:] // account → its scope
        private var loginOf: [Int: String] = [:] // scope → its login at the last load
        private var made = 0
        private var plain: Int? // the scope of the unprefixed IDs: the first one made
        /// The record is made again: only the plain scope's account keeps it, if it is there.
        mutating func restore() {
            let owner = held.first { $0.value == plain }
            held = owner.map { [$0.key: $0.value] } ?? [:]
            loginOf = loginOf.filter { $0.key == owner?.value }
            plain = owner?.value ?? 0 // without an owner, no account gets the plain IDs again
        }
        mutating func update(_ current: [(id: UUID, login: String)]) {
            held = held.filter { id, _ in current.contains { $0.id == id } }
            for (id, login) in current {
                if let scope = held[id] {
                    loginOf[scope] = login // edited or not: the account keeps its scope
                } else if let free = loginOf.filter({ $0.value == login && !held.values.contains($0.key) }).keys.min() {
                    held[id] = free // the earliest free scope of the login
                } else {
                    made += 1
                    loginOf[made] = login
                    held[id] = made
                    if plain == nil { plain = made }
                }
            }
        }
    }

    private struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next(_ bound: Int) -> Int {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((mixed ^ (mixed >> 31)) % UInt64(bound))
        }
    }

    private static func login(_ channel: Channel) -> String { String(channel.name.prefix { $0 != " " }) }

    private static func login(_ account: Provider) -> String {
        if case .xtreamCodes(_, let user, _) = account.type { return user }
        return "?"
    }

    // MARK: - Helpers

    private func load(_ accounts: [Provider]) async -> ProviderManager {
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: settingsFile,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [playlists] in playlists }, playlistSaver: { _ in }),
            store: .inMemory()
        )
        manager.sxmChannelMatcher = { _, _ in }
        manager.providerChannelLoader = { [unowned self] provider in
            let action = duringLoad
            duringLoad = nil
            await action?()
            guard let sent = servers[provider.id] ?? nil else { throw Offline() }
            return sent
        }
        manager.providers = accounts
        await manager.loadChannels()
        return manager
    }

    /// Turns the record into one stored before beads_mobilemusic-00um: one scope per login.
    /// `sharing`: account → the account whose login, and so scope, it shares.
    private func makeRecordOlder(sharing: [UUID: UUID]) async throws {
        let url = await persistence.baseDirectoryURL().appendingPathComponent(recordFile)
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let scopes = try XCTUnwrap(record.removeValue(forKey: "scopes") as? [[String: Any]])
        var logins: [String: Any] = [:]
        var loginOf: [String: String] = [:]
        for scope in scopes {
            let login = try XCTUnwrap(scope["login"] as? String)
            logins[login] = scope["scope"].map { ["scope": $0] } ?? [:]
            if let account = scope["account"] as? String { loginOf[account] = login }
        }
        for (account, sharer) in sharing { loginOf[account.uuidString] = loginOf[sharer.uuidString] }
        record["logins"] = logins
        record["accounts"] = loginOf.flatMap { [$0.key, $0.value] } // how JSONEncoder stores [UUID: String]
        try JSONSerialization.data(withJSONObject: record).write(to: url)
    }

    private func settings(startup: String, station: String, _ account: String) -> AppSettings {
        AppSettings(
            startupStreamID: startup,
            carPlayReconnectSpecificChannel: CarPlayResumeChannel(channelID: station, providerName: account)
        )
    }

    private func settingsModel(
        _ manager: ProviderManager, saver: SettingsViewModel.SettingsSaver? = nil
    ) -> SettingsViewModel {
        SettingsViewModel(
            audioPlayer: .shared, providerManager: manager, settingsFilename: settingsFile,
            automaticallyLoad: false, settingsSaver: saver
        )
    }

    private func favorites() async -> [String] {
        await persistence.loadOrDefault(from: Keys.favorites, default: [])
    }

    private func assertFavorites(_ expected: [String], line: UInt = #line) async {
        let saved: [String]? = try? await persistence.load(from: Keys.favorites)
        XCTAssertEqual(saved, expected, line: line)
    }

    private func channels(_ server: String, _ numbers: Int...) -> [Channel] {
        numbers.map { channel(String($0), "\(server) \($0)", address: "\(server)/\($0)") }
    }

    private func channel(_ id: String, _ name: String, address: String, group: String = "G") -> Channel {
        Channel(id: id, name: name, streamURL: Self.url(address), group: group)
    }

    private nonisolated static func url(_ path: String) -> URL { URL(string: "http://example.com/\(path)")! }

    private nonisolated static func xtream(_ user: String, password: String = "p") -> Provider.ProviderType {
        .xtreamCodes(host: url(""), username: user, password: password)
    }

    private func setReadable(_ readable: Bool, _ file: String) async throws {
        let path = await persistence.baseDirectoryURL().appendingPathComponent(file).path
        let permissions: Int = readable ? 0o600 : 0
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
    }

    private func setWritable(_ writable: Bool, _ folder: URL) throws {
        let permissions: Int = writable ? 0o755 : 0o555
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder.path)
    }
}
