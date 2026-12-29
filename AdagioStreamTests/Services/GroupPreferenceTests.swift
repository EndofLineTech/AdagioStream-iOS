import XCTest
@testable import AdagioStream

/// beads_mobilemusic-n3xc (parity-t68.42): favourite and enabled groups of an
/// account that is off, failing or not loaded yet must survive, as on Android.
@MainActor
final class GroupPreferenceTests: XCTestCase {
    private let persistence = PersistenceService.shared
    private let favoritesFile = Constants.StorageKeys.favoriteGroups
    private let enabledFile = Constants.StorageKeys.enabledGroups

    override func setUp() async throws { await clearFiles() }
    override func tearDown() async throws { await clearFiles() }

    private func clearFiles() async {
        await persistence.delete(Constants.StorageKeys.favoriteGroups)
        await persistence.delete(Constants.StorageKeys.enabledGroups)
        // Accounts of other tests would be taken for these, which have the same address.
        await persistence.delete(Constants.StorageKeys.channelIDs)
        // Without the record, the owner noted next to it would make the next load a restore.
        ChannelIDRecord.defaults.removeObject(forKey: ChannelIDRecord.ownerKey)
    }

    // MARK: - Favourite groups

    func testDisabledAccountKeepsItsFavoriteGroupsAndTheirPositions() async throws {
        try await persistence.save(["A1", "B1", "A2"], to: favoritesFile)
        let manager = makeManager(["A": ["A1", "A2"], "B": ["B1"]])

        await manager.toggleProviderEnabled(manager.providers[0])
        XCTAssertEqual(manager.favoriteGroupOrder, ["A1", "B1", "A2"])
        let saved = await savedFavorites()
        XCTAssertEqual(saved, ["A1", "B1", "A2"])

        await manager.toggleProviderEnabled(manager.providers[0])
        XCTAssertEqual(manager.sortedVisibleGroups.map(\.name), ["A1", "B1", "A2"])
    }

    /// parity-9f5: a deleted account's starred By Source groups go; another account's stay.
    func testDeletingAccountDropsItsFavoriteSourceGroups() async throws {
        try await persistence.save(["A — A1", "B — B1", "A1"], to: favoritesFile)
        let manager = makeManager(["A": ["A1"], "B": ["B1"]])
        await manager.deleteProvider(manager.providers[0])
        XCTAssertEqual(manager.favoriteGroupOrder, ["B — B1", "A1"])
        let saved = await savedFavorites()
        XCTAssertEqual(saved, ["B — B1", "A1"])
    }

    func testDeletingOneOfTwoSameNamedAccountsKeepsTheStarredGroups() async throws {
        try await persistence.save(["A — A1"], to: favoritesFile)
        let manager = makeManager(["A": ["A1"]])
        manager.providers.append(makeProvider("A"))
        await manager.deleteProvider(manager.providers[0])
        XCTAssertEqual(manager.favoriteGroupOrder, ["A — A1"])
    }

    func testFailingAccountKeepsItsFavoriteGroups() async throws {
        try await persistence.save(["A1", "B1"], to: favoritesFile)
        let manager = makeManager(["B": ["B1"]], failing: ["A"])
        await manager.loadChannels()
        let saved = await savedFavorites()
        XCTAssertEqual(saved, ["A1", "B1"])
    }

    /// Offline start: no channels at all, then the user favourites a custom group.
    func testFavoritingBeforeAnyAccountLoadsKeepsSavedOrder() async throws {
        try await persistence.save(["A1"], to: favoritesFile)
        let manager = makeManager([:], failing: ["A"])
        await manager.loadChannels()
        await manager.toggleGroupFavorite("Custom")
        let saved = await savedFavorites()
        XCTAssertEqual(saved, ["A1", "Custom"])
    }

    func testStartupWithoutAccountsLoadsFavoriteGroups() async throws {
        try await persistence.save(["A1"], to: favoritesFile)
        let manager = makeManager([:])
        await manager.loadPersistedSettings()
        await manager.loadChannelsWithoutProviders()
        await manager.toggleGroupFavorite("Custom")
        let saved = await savedFavorites()
        XCTAssertEqual(saved, ["A1", "Custom"])
    }

    /// Offsets come from the list on screen, which leaves out missing groups.
    func testReorderingMovesVisibleGroupsAroundMissingOnes() async throws {
        try await persistence.save(["A1", "B1", "B2"], to: favoritesFile)
        let manager = makeManager(["B": ["B1", "B2"]], failing: ["A"])
        await manager.loadChannels()
        manager.moveGroupFavorite(from: IndexSet(integer: 1), to: 0)
        XCTAssertEqual(manager.favoriteGroupOrder, ["A1", "B2", "B1"])
        // The save is an unawaited Task: let it land before tearDown and the next test.
        await waitForSavedFavorites(["A1", "B2", "B1"])
    }

    /// Two missing groups in a row, at the start and in the middle. Pure: no manager,
    /// no save (moveGroupFavorite saves in an unawaited Task).
    func testReorderingSkipsTwoMissingGroupsInARow() {
        let visible: [[String]] = [["B1"], ["B2"]]
        let atStart = ProviderManager.reorderedFavoriteOrder(
            ["A1", "A2", "B1", "B2"], groups: visible, from: IndexSet(integer: 1), to: 0
        )
        XCTAssertEqual(atStart, ["A1", "A2", "B2", "B1"])
        let inMiddle = ProviderManager.reorderedFavoriteOrder(
            ["B1", "A1", "A2", "B2"], groups: visible, from: IndexSet(integer: 1), to: 0
        )
        XCTAssertEqual(inMiddle, ["B2", "A1", "A2", "B1"])
    }

    func testUserCanStillRemoveAFavoriteGroup() async throws {
        try await persistence.save(["A1", "B1"], to: favoritesFile)
        let manager = makeManager(["B": ["B1"]], failing: ["A"])
        await manager.loadChannels()
        await manager.toggleGroupFavorite("B1")
        let saved = await savedFavorites()
        XCTAssertEqual(saved, ["A1"])
    }

    // MARK: - Enabled / hidden groups

    /// "B1" is hidden. Without account A every loaded group is on, which must not
    /// turn into "all groups enabled".
    func testHiddenGroupStaysHiddenAfterItsAccountWasOff() async throws {
        try await persistence.save(["A1"], to: enabledFile)
        let manager = makeManager(["A": ["A1"], "B": ["B1"]])
        await manager.toggleProviderEnabled(manager.providers[1])
        await manager.toggleProviderEnabled(manager.providers[1])
        XCTAssertTrue(manager.isGroupEnabled("A1"))
        XCTAssertFalse(manager.isGroupEnabled("B1"))
    }

    func testEnabledGroupStaysEnabledAfterItsAccountWasOff() async throws {
        try await persistence.save(["A1", "B1"], to: enabledFile)
        let manager = makeManager(["A": ["A1", "A2"], "B": ["B1"]])
        await manager.toggleProviderEnabled(manager.providers[1])
        XCTAssertEqual(manager.enabledGroups, ["A1"], "Settings counts only groups that exist now")
        await manager.toggleProviderEnabled(manager.providers[1])
        XCTAssertTrue(manager.isGroupEnabled("B1"))
        XCTAssertFalse(manager.isGroupEnabled("A2"))
    }

    /// Every enabled group is missing: that must not read as "all enabled" later.
    func testHidingSurvivesWhenNoEnabledGroupIsLoaded() async throws {
        try await persistence.save(["A1"], to: enabledFile)
        let manager = makeManager(["B": ["B1"]], failing: ["A"])
        await manager.loadChannels()
        await manager.loadChannels()
        XCTAssertFalse(manager.isGroupEnabled("B1"))
        let saved = await savedEnabled()
        XCTAssertEqual(saved, ["A1"])
    }

    /// A panel that answers with an empty list counts as not loaded.
    func testEmptyAccountKeepsHiddenGroups() async throws {
        try await persistence.save(["A1"], to: enabledFile)
        let manager = makeManager(["A": ["A1"], "B": []])
        await manager.loadChannels()
        let saved = await savedEnabled()
        XCTAssertEqual(saved, ["A1"])
    }

    func testTogglingWhileAnAccountIsOffKeepsItsEnabledGroups() async throws {
        try await persistence.save(["A1", "B1"], to: enabledFile)
        let manager = makeManager(["B": ["B1", "B2"]], failing: ["A"])
        await manager.loadChannels()
        await manager.toggleGroupEnabled("B2")
        let saved = await savedEnabled()
        XCTAssertEqual(saved, ["A1", "B1", "B2"])
    }

    /// With every account loaded, a full set still means "all", so groups the
    /// provider adds later are shown.
    func testEnablingTheLastHiddenGroupStillMeansAllEnabled() async throws {
        try await persistence.save(["A1", "Gone"], to: enabledFile)
        let manager = makeManager(["A": ["A1", "A2"]])
        await manager.loadChannels()
        await manager.toggleGroupEnabled("A2")
        XCTAssertNil(manager.enabledGroups)
    }

    // Hiding one group while another account is missing (parity-t68.44)

    func testHidingAGroupKeepsTheGroupsOfAnAccountThatIsOff() async throws {
        let manager = makeManager(["A": ["A1", "A2"], "B": ["B1"]])
        await manager.toggleProviderEnabled(manager.providers[1])
        await manager.toggleGroupEnabled("A1")
        XCTAssertEqual(manager.enabledGroups, ["A2"])

        let relaunched = makeManager(["A": ["A1", "A2"], "B": ["B1"]])
        relaunched.providers = manager.providers
        await relaunched.toggleProviderEnabled(relaunched.providers[1])
        XCTAssertEqual(relaunched.enabledGroups, ["A2", "B1"])
        // B is back, so from here on its groups are part of the choice like all others.
        await relaunched.toggleGroupEnabled("B1")
        await relaunched.loadChannels()
        XCTAssertEqual(relaunched.enabledGroups, ["A2"])
    }

    func testHidingAGroupKeepsTheGroupsOfAnAccountThatFails() async throws {
        let manager = makeManager(["A": ["A1", "A2"]], failing: ["B"])
        await manager.loadChannels()
        await manager.toggleGroupEnabled("A1")
        manager.providerChannelLoader = { provider in
            let names: [String] = provider.name == "A" ? ["A1", "A2"] : ["B1", "B2"]
            return names.map(Self.makeChannel)
        }
        await manager.loadChannels()
        XCTAssertEqual(manager.enabledGroups, ["A2", "B1", "B2"])
        await manager.toggleGroupEnabled("A1")
        XCTAssertNil(manager.enabledGroups)
    }

    /// Two accounts with the same groups, used one at a time: a hidden name stays hidden.
    func testAHiddenNameStaysHiddenInAnAccountThatWasOff() async throws {
        let manager = makeManager(["A": ["Sports", "Kids"], "B": ["Sports", "Kids", "News"]])
        manager.providerChannelLoader = { provider in
            let names: [String] = provider.name == "A" ? ["Sports", "Kids"] : ["Sports", "Kids", "News"]
            return names.map { name in
                let url = URL(string: "https://example.com/\(provider.name)/\(name)")!
                return Channel(id: provider.name + name, name: name, streamURL: url, group: name)
            }
        }
        await manager.toggleProviderEnabled(manager.providers[1])
        await manager.toggleGroupEnabled("Sports")
        await manager.toggleGroupEnabled("Kids")
        await manager.toggleGroupEnabled("Kids") // and back
        await manager.toggleProviderEnabled(manager.providers[0])
        await manager.toggleProviderEnabled(manager.providers[1])
        XCTAssertEqual(manager.enabledGroups, ["Kids", "News"])
    }

    func testDisableAllAlsoCoversAnAccountThatIsOff() async throws {
        let manager = makeManager(["A": ["A1", "A2"], "B": ["B1"]])
        await manager.toggleProviderEnabled(manager.providers[1])
        await manager.toggleGroupEnabled("A1")
        await manager.setAllGroupsEnabled(false)
        await manager.toggleProviderEnabled(manager.providers[1])
        XCTAssertEqual(manager.enabledGroups, [])
    }

    func testAddingAnAccountKeepsTheGroupsOfOneThatIsOff() async throws {
        let manager = makeManager(["A": ["A1"], "B": ["B1"], "C": ["C1"]])
        let added = manager.providers.removeLast()
        await manager.toggleProviderEnabled(manager.providers[1])
        await manager.addProvider(added)
        await manager.toggleProviderEnabled(manager.providers[1])
        XCTAssertEqual(manager.enabledGroups, ["A1", "B1"])
    }

    func testAddingAnAccountHidesOnlyItsOwnGroups() async throws {
        try await persistence.save(["A1"], to: enabledFile)
        let manager = makeManager(["A": ["A1"], "B": ["B1"]])
        let added = manager.providers.removeLast()
        // Account A has not loaded in this session, so its groups look new.
        await manager.addProvider(added)
        XCTAssertTrue(manager.isGroupEnabled("A1"))
        XCTAssertFalse(manager.isGroupEnabled("B1"))
        XCTAssertEqual(manager.newProviderInfo?.groupCount, 1)
    }

    /// Nobody asked to hide anything, so this must not be stored as "all hidden".
    func testAddingTheFirstAccountShowsItsGroups() async throws {
        let manager = makeManager(["A": ["A1"]])
        let added = manager.providers.removeLast()
        await manager.addProvider(added)
        XCTAssertTrue(manager.isGroupEnabled("A1"))
        await manager.loadChannels()
        XCTAssertTrue(manager.isGroupEnabled("A1"))
    }

    /// A is on screen, then fails during the reload that adding B starts.
    func testAddingAnAccountWhileAnotherFailsKeepsItsGroupsShown() async throws {
        let manager = makeManager(["A": ["A1"], "B": ["B1"]])
        let added = manager.providers.removeLast()
        await manager.loadChannels()
        let loadAll = manager.providerChannelLoader
        manager.providerChannelLoader = { provider in
            guard provider.name == "B" else { throw Offline() }
            return [Self.makeChannel("B1")]
        }
        await manager.addProvider(added)
        let saved = await savedEnabled()
        XCTAssertEqual(saved, ["A1"])

        manager.providerChannelLoader = loadAll
        await manager.loadChannels()
        XCTAssertTrue(manager.isGroupEnabled("A1"))
        XCTAssertFalse(manager.isGroupEnabled("B1"))
    }

    /// Favourites outlive their account, but they are not groups the user still has.
    func testReplacingTheOnlyAccountShowsTheNewGroups() async throws {
        let manager = makeManager(["A": ["Sports"], "B": ["B1", "B2"]])
        let added = manager.providers.removeLast()
        await manager.loadChannels()
        await manager.toggleGroupFavorite("Sports")
        await manager.deleteProvider(manager.providers[0])
        await manager.addProvider(added)
        XCTAssertTrue(manager.isGroupEnabled("B1"))
        XCTAssertNil(manager.enabledGroups)
        let saved = await savedEnabled()
        XCTAssertEqual(saved, [])
    }

    /// A has not loaded since launch; only a custom playlist is on screen.
    func testAddingAnAccountWithOnlyCustomGroupsLoadedHidesNothing() async throws {
        let stored = [Self.makePlaylist(["Mine"])]
        let playlists = CustomPlaylistManager(playlistLoader: { stored }, playlistSaver: { _ in })
        let manager = makeManager(["B": ["B1"]], failing: ["A"], playlists: playlists)
        let added = manager.providers.removeLast()
        await manager.loadChannels()
        await manager.addProvider(added)
        XCTAssertNil(manager.enabledGroups)
    }

    func testAddingAnAccountAfterDisableAllKeepsEverythingHidden() async throws {
        let manager = makeManager(["A": ["A1"], "B": ["B1"]])
        let added = manager.providers.removeLast()
        await manager.loadChannels()
        await manager.setAllGroupsEnabled(false)
        await manager.addProvider(added)
        await manager.loadChannels()
        XCTAssertEqual(manager.enabledGroups, [])
    }

    /// The account now points at a service that has none of the saved group names.
    func testEditingAnAccountToANewServiceKeepsSavedNamesAndReportsAllHidden() async throws {
        try await persistence.save(["A1", "A2"], to: enabledFile)
        var served: [String] = ["A1", "A2", "A3"] // A3 stays hidden, so the list is not "all shown"
        let manager = makeManager([:], failing: ["A"])
        manager.providerChannelLoader = { _ in served.map(Self.makeChannel) }
        await manager.loadChannels()
        XCTAssertFalse(manager.channels.isEmpty)

        served = ["N1", "N2"]
        await manager.updateProvider(manager.providers[0])

        XCTAssertTrue(manager.channels.isEmpty)
        let state = ChannelListEmptyState.resolve(
            channelCount: manager.channels.count,
            groupCount: manager.allGroupCounts.count,
            providerCount: manager.providers.count,
            loadFailed: manager.channelLoadError != nil
        )
        XCTAssertEqual(state, .allGroupsHidden)
        let saved = await savedEnabled()
        XCTAssertEqual(saved, ["A1", "A2"])
    }

    func testEmptyStateChoice() {
        typealias State = ChannelListEmptyState
        // (channels, groups, providers, loadFailed)
        XCTAssertEqual(State.resolve(channelCount: 0, groupCount: 2, providerCount: 0, loadFailed: false), .allGroupsHidden)
        XCTAssertEqual(State.resolve(channelCount: 0, groupCount: 2, providerCount: 2, loadFailed: false), .allGroupsHidden)
        XCTAssertEqual(State.resolve(channelCount: 0, groupCount: 2, providerCount: 2, loadFailed: true), .loadFailed)
        XCTAssertEqual(State.resolve(channelCount: 0, groupCount: 0, providerCount: 2, loadFailed: true), .loadFailed)
        XCTAssertEqual(State.resolve(channelCount: 0, groupCount: 0, providerCount: 0, loadFailed: false), .noAccounts)
        XCTAssertEqual(State.resolve(channelCount: 0, groupCount: 0, providerCount: 1, loadFailed: false), .noChannels)
        XCTAssertNil(State.resolve(channelCount: 1, groupCount: 2, providerCount: 1, loadFailed: false))
        XCTAssertNil(State.resolve(channelCount: 1, groupCount: 2, providerCount: 1, loadFailed: true))
    }

    // MARK: - First-run setup saved twice (beads_mobilemusic-m4bn)

    func testSavingSetupAgainUpdatesTheAccountAndKeepsGroupChoices() async throws {
        let manager = makeManager(["A": ["A1", "A2"]])
        let account = manager.providers.removeLast()
        await manager.saveNewProvider(account, enableAllGroups: true)
        await manager.toggleGroupEnabled("A2")

        await manager.saveNewProvider(account, enableAllGroups: true)
        XCTAssertEqual(manager.providers.map(\.id), [account.id])
        XCTAssertFalse(manager.isGroupEnabled("A2"))
    }

    func testSavingSetupAgainWithANewAddressShowsEveryGroup() async throws {
        let manager = makeManager(["A": ["A1", "A2"]])
        var account = manager.providers.removeLast()
        await manager.saveNewProvider(account, enableAllGroups: true)
        await manager.toggleGroupEnabled("A2")

        account.type = makeProvider("Other").type
        await manager.saveNewProvider(account, enableAllGroups: true)
        XCTAssertEqual(manager.providers.map(\.type), [account.type])
        XCTAssertTrue(manager.isGroupEnabled("A2"))
    }

    /// The first try was rejected, so nothing was saved and the next one adds.
    func testSavingSetupAfterARejectedTryAdds() async throws {
        let manager = makeManager(["A": ["A1"]])
        var account = manager.providers.removeLast()
        account.name = "Nope"
        await manager.saveNewProvider(account, enableAllGroups: true)
        XCTAssertTrue(manager.providers.isEmpty)
        account.name = "A"
        await manager.saveNewProvider(account, enableAllGroups: true)
        XCTAssertEqual(manager.providers.map(\.name), ["A"])
    }

    /// The add form: the retry updates the stored account and leaves other choices alone.
    func testSavingTheAddFormAgainKeepsOtherGroupsHidden() async throws {
        try await persistence.save(["A1"], to: enabledFile)
        let manager = makeManager(["A": ["A1", "A2"], "B": ["B1"]])
        var added = manager.providers.removeLast()
        await manager.loadChannels()
        await manager.saveNewProvider(added)
        added.type = makeProvider("Other").type
        added.stripStreamIDs = true
        await manager.saveNewProvider(added)
        XCTAssertEqual(manager.providers.map(\.name), ["A", "B"])
        XCTAssertEqual(manager.providers[1].type, added.type)
        XCTAssertTrue(manager.providers[1].stripStreamIDs)
        XCTAssertEqual(manager.enabledGroups, ["A1"])
    }

    // MARK: - Account form (beads_mobilemusic-o4eg)

    /// The forms show `error` and stay open, so a guide that doesn't load must not set it.
    func testAGuideThatFailsToLoadIsNotAnAccountError() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let playlist = folder.appendingPathComponent("list.m3u")
        let text = "#EXTM3U\n#EXTINF:-1 group-title=\"A1\",One\nhttps://example.com/one\n"
        try Data(text.utf8).write(to: playlist)
        let missingGuide = folder.appendingPathComponent("missing.xml")

        let manager = makeManager([:])
        manager.providerChannelLoader = nil
        let account = Provider(name: "A", type: .m3u(url: playlist, epgURL: missingGuide))
        for _ in 1...2 { // add, then save again
            await manager.saveNewProvider(account, enableAllGroups: true)
            XCTAssertNil(manager.error)
            XCTAssertEqual(manager.providers.map(\.id), [account.id])
            XCTAssertEqual(manager.channels.map(\.name), ["One"])
        }
    }

    /// Closing the form cancels its save. Once the account is stored, the reload must finish.
    func testCancellingAfterTheAccountIsStoredStillLoadsEveryAccount() async throws {
        let manager = makeManager(["A": ["A1"], "B": ["B1"]])
        let added = manager.providers.removeLast()
        await manager.loadChannels()

        let gate = Gate()
        manager.providerChannelLoader = { provider in
            if manager.providers.count == 2 {
                await gate.hold()
                try Task.checkCancellation() // as a download would
            }
            return [Self.makeChannel(provider.name + "1")]
        }
        let save = Task { await manager.saveNewProvider(added) }
        await fulfillment(of: [gate.reached], timeout: 5)
        save.cancel()
        gate.open()
        _ = await save.value

        XCTAssertNil(manager.error)
        XCTAssertEqual(manager.channelCountByProvider.count, 2)
        XCTAssertEqual(Set(manager.allGroupCounts.keys), ["A1", "B1"])
    }

    /// The forms close on `true`; the Live list shows what didn't load.
    func testASavedAccountCountsAsSavedWhenAnotherDoesNotLoad() async throws {
        let manager = makeManager(["A": ["A1"]], failing: ["B"])
        let added = manager.providers.removeFirst()
        let wasAdded: Bool = await manager.saveNewProvider(added)
        XCTAssertTrue(wasAdded)
        XCTAssertNotNil(manager.error)
        XCTAssertEqual(manager.error, manager.channelLoadError)
        var renamed = added
        renamed.stripStreamIDs = true
        let wasUpdated: Bool = await manager.updateProvider(renamed)
        XCTAssertTrue(wasUpdated)
        XCTAssertEqual(manager.providers.map(\.name), ["B", "A"])

        let rejected: Bool = await manager.saveNewProvider(makeProvider("Nope"))
        XCTAssertFalse(rejected)
        XCTAssertEqual(manager.providers.count, 2)
    }

    /// Closing the form during the check is not an error. What the last load said stays.
    func testCancellingTheCheckLeavesNoError() async throws {
        for failing in [[], ["B"]] {
            let manager = makeManager(["A": ["A1"]], failing: failing)
            let added = manager.providers.removeFirst()
            await manager.loadChannels()
            let before = manager.error
            let gate = Gate()
            manager.providerChannelLoader = { _ in
                await gate.hold()
                throw URLError(.cancelled) // as a download does
            }
            let save = Task { await manager.saveNewProvider(added) }
            await fulfillment(of: [gate.reached], timeout: 5)
            save.cancel()
            gate.open()
            _ = await save.value
            XCTAssertEqual(manager.error, before)
            XCTAssertEqual(before == nil, failing.isEmpty)
        }
    }

    func testCancellingTheCheckStoresNothing() async throws {
        let manager = makeManager(["A": ["A1"]])
        let added = manager.providers.removeLast()
        let gate = Gate()
        manager.providerChannelLoader = { _ in
            await gate.hold()
            return [Self.makeChannel("A1")]
        }
        let save = Task { await manager.saveNewProvider(added) }
        await fulfillment(of: [gate.reached], timeout: 5)
        save.cancel()
        gate.open()
        _ = await save.value
        XCTAssertTrue(manager.providers.isEmpty)
    }

    /// A load now outlives its form, so an account added or deleted meanwhile must count.
    func testAccountChangesDuringALoadAreLoadedToo() async throws {
        let manager = makeManager(["A": ["A1"], "B": ["B1"]])
        let added = manager.providers.removeLast()
        let first = manager.providers[0]
        var gate = Gate()
        manager.providerChannelLoader = { provider in
            if provider.name == "A" { await gate.hold() }
            return [Self.makeChannel(provider.name + "1")]
        }
        let load = Task { await manager.loadChannels() }
        await fulfillment(of: [gate.reached], timeout: 5)
        let save = Task { await manager.saveNewProvider(added, enableAllGroups: true) }
        for _ in 0..<500 where manager.providers.count < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        gate.open()
        _ = await save.value
        await load.value
        XCTAssertEqual(Set(manager.channels.map(\.group)), ["A1", "B1"])

        gate = Gate()
        let reload = Task { await manager.loadChannels() }
        await fulfillment(of: [gate.reached], timeout: 5)
        await manager.deleteProvider(first)
        gate.open()
        await reload.value
        XCTAssertEqual(manager.channels.map(\.group), ["B1"])
    }

    /// Delete All Data empties the list, then loads: it must not wait for a slow server.
    func testLoadingWithNoAccountsLeftStopsTheRunningLoad() async throws {
        let manager = makeManager(["A": ["A1"]])
        let started = expectation(description: "load started")
        started.assertForOverFulfill = false
        manager.providerChannelLoader = { _ in
            started.fulfill()
            try await Task.sleep(nanoseconds: 30_000_000_000) // throws when cancelled, like a download
            return [Self.makeChannel("A1")]
        }
        let slow = Task { await manager.loadChannels() }
        await fulfillment(of: [started], timeout: 5)
        manager.providers = []
        let finished = expectation(description: "load finished")
        Task {
            await manager.loadChannels()
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 10)
        XCTAssertTrue(manager.channels.isEmpty)
        XCTAssertNil(manager.error)
        XCTAssertFalse(manager.isLoading)
        await slow.value
    }

    // MARK: - Unreadable file

    private func enabledFileURL() async -> URL {
        await persistence.baseDirectoryURL().appendingPathComponent(enabledFile)
    }

    /// A file that can't be read is left alone, even by a later account change.
    func testUnreadableEnabledFileIsKeptUntilTheUserChangesAGroup() async throws {
        let garbage = Data("not json".utf8)
        let url = await enabledFileURL()
        try garbage.write(to: url)
        let manager = makeManager(["A": ["A1"], "B": ["B1"]])
        await manager.loadChannels()
        XCTAssertEqual(try Data(contentsOf: url), garbage)

        let added = manager.providers.removeLast()
        await manager.addProvider(added, enableAllGroups: true)
        XCTAssertEqual(try Data(contentsOf: url), garbage)

        await manager.toggleGroupEnabled("A1")
        let saved = await savedEnabled()
        XCTAssertEqual(saved, ["B1"])
    }

    /// The file is readable again by the time the user turns A2 off: the change
    /// builds on what it holds (A2 off either way), not on what was loaded, and
    /// "Z9" (an account that isn't loaded) stays. Not every loaded group is on, so
    /// the list does not collapse to "all shown".
    func testGroupChangeRereadsAFileThatWasUnreadable() async throws {
        for stored in [["A1", "Z9"], ["A1", "A2", "Z9"]] {
            let url = await enabledFileURL()
            try Data("not json".utf8).write(to: url)
            let manager = makeManager(["A": ["A1", "A2", "A3"]])
            await manager.loadChannels()
            XCTAssertTrue(manager.isGroupEnabled("A2"))

            try await persistence.save(stored, to: enabledFile)
            await manager.toggleGroupEnabled("A2")
            let saved = await savedEnabled()
            XCTAssertEqual(saved, ["A1", "Z9"], "stored: \(stored)")
            XCTAssertFalse(manager.isGroupEnabled("A2"))
        }
    }

    // MARK: - Every group hidden (beads_mobilemusic-m4bn)

    func testDisableAllSurvivesARefreshAndARelaunch() async throws {
        let manager = makeManager(["A": ["A1", "A2"]])
        await manager.loadChannels()
        await manager.setAllGroupsEnabled(false)
        await manager.loadChannels()
        XCTAssertEqual(manager.enabledGroups, [])
        XCTAssertTrue(manager.channels.isEmpty)

        let relaunched = makeManager(["A": ["A1", "A2"]])
        await relaunched.loadPersistedSettings()
        await relaunched.loadChannels()
        XCTAssertTrue(relaunched.channels.isEmpty)
        XCTAssertEqual(relaunched.enabledGroups, [], "the stored marker is never a group")
    }

    func testHidingTheLastVisibleGroupSurvivesARefresh() async throws {
        let manager = makeManager(["A": ["A1"]])
        await manager.loadChannels()
        await manager.toggleGroupEnabled("A1")
        await manager.loadChannels()
        XCTAssertFalse(manager.isGroupEnabled("A1"))
    }

    func testShowingAGroupAfterDisableAllStoresOnlyThatGroup() async throws {
        let manager = makeManager(["A": ["A1", "A2"]])
        await manager.loadChannels()
        await manager.setAllGroupsEnabled(false)
        await manager.loadChannels()
        await manager.toggleGroupEnabled("A1")
        let saved = await savedEnabled()
        XCTAssertEqual(saved, ["A1"])
    }

    /// An older build that shows one group again keeps the marker next to it.
    func testMarkerLeftByAnOlderBuildIsIgnored() async throws {
        try await persistence.save([ProviderManager.allGroupsHiddenMarker, "A1"], to: enabledFile)
        let manager = makeManager(["A": ["A1", "A2"]])
        await manager.loadChannels()
        XCTAssertEqual(manager.enabledGroups, ["A1"])
    }

    /// Older builds left an empty list behind by mistake, so it still means "all shown".
    func testEnabledFileWithAnEmptyListIsRemoved() async throws {
        try await persistence.save([String](), to: enabledFile)
        let manager = makeManager(["A": ["A1"]])
        await manager.loadChannels()
        let url = await enabledFileURL()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(manager.enabledGroups)
    }

    // MARK: - Grouping by account or source (beads_mobilemusic-m4bn)

    /// Names are chosen so that neither alphabetical nor random order can pass.
    func testProviderOrderHoldsInEveryGroupingMode() async {
        let names: [String] = ["H", "C", "G", "A", "F", "B", "E", "D"]
        var groups: [String: [String]] = [:]
        for name in names { groups[name] = [name + "1"] }
        let manager = makeManager(groups)
        manager.providers = names.map(makeProvider)
        await manager.loadChannels()

        manager.channelGroupingMode = .byProvider
        manager.rebuildVisibleGroups()
        XCTAssertEqual(manager.sortedVisibleGroups.map(\.name), names)

        manager.channelGroupingMode = .bySource
        manager.rebuildVisibleGroups()
        let sources: [String] = names.map { "\($0) — \($0)1" }
        XCTAssertEqual(manager.sortedVisibleGroups.map(\.name), sources)
    }

    // MARK: - Custom playlist groups (beads_mobilemusic-m4bn)

    func testNewCustomGroupIsStoredAsVisible() async throws {
        try await persistence.save(["A1"], to: enabledFile)
        let manager = makeManager(["A": ["A1", "A2"]])
        await manager.loadPersistedSettings()
        await manager.loadChannels()
        manager.rebuildWithCustomPlaylists(from: [Self.makePlaylist(["Mine"])])
        XCTAssertTrue(manager.isGroupEnabled("Mine"))
        let saved = await waitForSavedEnabled(["A1", "Mine"])
        XCTAssertEqual(saved, ["A1", "Mine"])
    }

    /// The refresh starts before the new group has been stored.
    func testNewCustomGroupSurvivesAnImmediateRefresh() async throws {
        try await persistence.save(["A1"], to: enabledFile)
        let playlists = CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in })
        let manager = makeManager(["A": ["A1", "A2"]], playlists: playlists)
        await manager.loadPersistedSettings()
        await manager.loadChannels()
        await addGroup("Mine", to: playlists)
        manager.rebuildWithCustomPlaylists(from: playlists.playlists)
        await manager.loadChannels()
        XCTAssertTrue(manager.isGroupEnabled("Mine"))
        XCTAssertFalse(manager.isGroupEnabled("A2"))
    }

    // MARK: - Hiding hides only the provider's channels (beads_mobilemusic-o3ot, parity-t68.49)

    /// A group hidden in an older build, when custom groups could still be hidden, is shown.
    func testCustomOnlyGroupHiddenByAnOlderBuildIsShownAndHasNoHide() async throws {
        try await persistence.save(["Shown"], to: enabledFile)
        let stored = [Self.makePlaylist(["Shown", "Hidden"])]
        let playlists = CustomPlaylistManager(playlistLoader: { stored }, playlistSaver: { _ in })
        let manager = makeManager([:], playlists: playlists)
        await manager.loadPersistedSettings()
        await manager.loadChannelsWithoutProviders()
        XCTAssertEqual(manager.channels.map(\.group), ["Shown", "Hidden"])
        XCTAssertFalse(manager.canHideGroup("Hidden"))
    }

    func testHidingAGroupKeepsTheCustomChannelsOfThatNameAndUnhideBringsBackTheRest() async throws {
        let stored = [Self.makePlaylist(["Sports"])]
        let playlists = CustomPlaylistManager(playlistLoader: { stored }, playlistSaver: { _ in })
        let manager = makeManager(["A": ["Sports", "News"]], playlists: playlists)
        await manager.loadPersistedSettings()
        await manager.loadChannels()
        XCTAssertTrue(manager.canHideGroup("Sports"))
        XCTAssertEqual(manager.providerGroupCounts["Sports"], 1) // what the switch controls

        XCTAssertTrue(manager.offersHideGroup("Sports"))

        await manager.toggleGroupEnabled("Sports") // Hide Group
        let sports = manager.channels.filter { $0.group == "Sports" }
        XCTAssertEqual(sports.map(\.isCustomPlaylist), [true])
        // The custom part left on screen offers no Hide: it would show the provider's part again.
        XCTAssertFalse(manager.offersHideGroup("Sports"))

        await manager.toggleGroupEnabled("Sports") // Group Management's switch shows it again
        XCTAssertEqual(manager.channels.filter { $0.group == "Sports" }.count, 2)
        XCTAssertNil(manager.enabledGroups)
    }

    func testDisableAllHidesOnlyProviderChannels() async throws {
        let stored = [Self.makePlaylist(["Sports", "Mine"])]
        let playlists = CustomPlaylistManager(playlistLoader: { stored }, playlistSaver: { _ in })
        let manager = makeManager(["A": ["Sports", "News"]], playlists: playlists)
        await manager.loadPersistedSettings()
        await manager.loadChannels()
        await manager.setAllGroupsEnabled(false)
        XCTAssertEqual(manager.channels.map(\.isCustomPlaylist), [true, true])
    }

    /// As on Android: the custom part goes after every other group, favourite or not, in playlist order.
    func testCustomPartOfAHiddenGroupGoesLastEvenAsAFavorite() async throws {
        let stored = [Self.makePlaylist(["Talk", "Sports"])]
        let playlists = CustomPlaylistManager(playlistLoader: { stored }, playlistSaver: { _ in })
        let manager = makeManager(["A": ["Sports", "Talk", "News"]], playlists: playlists)
        await manager.loadPersistedSettings()
        await manager.loadChannels()
        await manager.toggleGroupFavorite("Sports")
        XCTAssertEqual(manager.sortedVisibleGroups.map(\.name), ["Sports", "Talk", "News"])

        await manager.toggleGroupEnabled("Talk")
        await manager.toggleGroupEnabled("Sports")
        XCTAssertEqual(manager.sortedVisibleGroups.map(\.name), ["News", "Talk", "Sports"])
        // CarPlay's root list sorts with the same rule.
        let names = Set(manager.visibleChannels.map(\.group))
        let carPlay = names.sorted(by: manager.groupOrder(for: manager.visibleChannels))
        XCTAssertEqual(carPlay, ["News", "Talk", "Sports"])
    }

    /// Creating a custom group must not show again the provider group the user hid.
    func testNewCustomGroupKeepsTheProviderGroupOfThatNameHidden() async throws {
        let manager = makeManager(["A": ["Sports", "News"]])
        await manager.loadPersistedSettings()
        await manager.loadChannels()
        manager.rebuildWithCustomPlaylists(from: [])
        await manager.toggleGroupEnabled("Sports")
        manager.rebuildWithCustomPlaylists(from: [Self.makePlaylist(["Sports"])])
        XCTAssertFalse(manager.isGroupEnabled("Sports"))
        XCTAssertEqual(manager.channels.filter { $0.group == "Sports" }.map(\.isCustomPlaylist), [true])
        let saved = await savedEnabled()
        XCTAssertEqual(saved, ["News"])
    }

    /// With nothing hidden, no group counts as hidden: a favourite the provider lists later comes first.
    func testFavoriteGroupComesFirstWhileNothingIsHidden() async throws {
        let manager = makeManager(["A": ["Sports", "News"]])
        await manager.loadPersistedSettings()
        await manager.loadChannels()
        await manager.toggleGroupFavorite("News")
        XCTAssertNil(manager.enabledGroups)
        XCTAssertEqual(manager.sortedVisibleGroups.map(\.name), ["News", "Sports"])
        let names = Set(manager.visibleChannels.map(\.group))
        XCTAssertEqual(names.sorted(by: manager.groupOrder(for: manager.visibleChannels)), ["News", "Sports"])
    }

    // MARK: - CarPlay search (beads_mobilemusic-4ie2)

    /// `visibleChannels`, which the car searches, has the custom entries once and no hidden
    /// provider channels; the custom channels of a hidden group's name stay (o3ot).
    func testCarSearchFindsCustomEntriesButNoHiddenGroups() async throws {
        let stored = [Self.makePlaylist(["Rock mine", "Rock three"])]
        let playlists = CustomPlaylistManager(playlistLoader: { stored }, playlistSaver: { _ in })
        let manager = makeManager(["A": ["Rock", "Rock two", "Rock three"]], playlists: playlists)
        await manager.loadPersistedSettings()
        await manager.loadChannels()
        await manager.toggleGroupEnabled("Rock two")
        await manager.toggleGroupEnabled("Rock three")
        let found: [Channel] = CarPlayChannelSearch.results(for: "ROCK", in: manager.visibleChannels, limit: 10)
        XCTAssertEqual(found.map(\.group), ["Rock", "Rock mine", "Rock three"])
        XCTAssertEqual(found.map(\.isCustomPlaylist), [false, true, true])
    }

    // MARK: - One entry in two playlists (beads_mobilemusic-wu6z, parity-63q)

    /// As on Android (AccountManager.groupsWithCustom): one entry in two playlists shows once per
    /// playlist in every grouping mode, in the lists CarPlay and the car's search use, with a row ID
    /// of its own; one star covers both copies.
    func testAnEntryInTwoPlaylistsShowsOncePerPlaylist() async throws {
        let entry = CustomPlaylistEntry(name: "Mine", streamURL: URL(string: "https://example.com/custom/mine")!)
        let stored = ["P1", "P2"].map {
            CustomPlaylist(name: $0, groups: [CustomPlaylistGroup(name: "Rock", entries: [entry])])
        }
        let playlists = CustomPlaylistManager(playlistLoader: { stored }, playlistSaver: { _ in })
        let manager = makeManager(["A": ["News"]], playlists: playlists)
        await manager.loadPersistedSettings()
        await manager.loadChannels()
        var copies: [Channel] { manager.visibleChannels.filter(\.isCustomPlaylist) }

        XCTAssertEqual(copies.map(\.providerName), ["P1", "P2"])
        XCTAssertEqual(manager.sortedVisibleGroups.map(\.name), ["News", "Rock"])
        let rows = manager.sortedVisibleGroups[1].channels.rows
        XCTAssertEqual(rows.map(\.channel.providerName), ["P1", "P2"])
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
        let found: [Channel] = CarPlayChannelSearch.results(for: "mine", in: manager.visibleChannels, limit: 10)
        XCTAssertEqual(found.count, 2)

        manager.channelGroupingMode = .byProvider
        manager.rebuildVisibleGroups()
        XCTAssertEqual(manager.sortedVisibleGroups.map(\.name), ["A", "P1", "P2"])
        manager.channelGroupingMode = .bySource
        manager.rebuildVisibleGroups()
        XCTAssertEqual(manager.sortedVisibleGroups.map(\.name), ["A — News", "P1 — Rock", "P2 — Rock"])

        await manager.toggleFavorite(copies[1])
        XCTAssertEqual(copies.map(\.isFavorite), [true, true])
        XCTAssertEqual(manager.favoriteChannels.count, 1)
        await manager.toggleFavorite(copies[0])
        XCTAssertEqual(copies.map(\.isFavorite), [false, false])
        XCTAssertEqual(manager.favoriteChannels.count, 0)
    }

    // MARK: - Exact copies in Favorites (beads_mobilemusic-m51g: one row each, as on Android)

    func testRemovingAFavoriteLeavesItsExactCopies() async throws {
        let favorites = Constants.StorageKeys.favorites
        for useOffsets in [false, true] {
            try await persistence.save(["x", "x#2", "y"], to: favorites)
            let manager = makeManager(["A": []])
            manager.providerChannelLoader = { _ in
                [("x", "same"), ("x#2", "same"), ("y", "other")].map { id, path in
                    Channel(id: id, name: id, streamURL: URL(string: "https://example.com/\(path)")!, group: "G")
                }
            }
            await manager.loadChannels()
            XCTAssertEqual(manager.favoriteChannels.map(\.id), ["x", "x#2", "y"])
            let row = manager.favoriteChannels[0]
            if useOffsets {
                manager.removeFavorite(at: IndexSet(integer: 0))
            } else {
                await manager.toggleFavorite(row)
            }
            XCTAssertEqual(manager.favoriteOrder, ["x#2", "y"])
            XCTAssertEqual(manager.favoriteChannels.map(\.id), ["x#2", "y"])
            XCTAssertEqual(manager.channels.filter(\.isFavorite).map(\.id), ["x#2", "y"])
            // Let the unawaited save land before the file is removed.
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        await persistence.delete(favorites)
    }

    // MARK: - Helpers

    private static func makePlaylist(_ groups: [String]) -> CustomPlaylist {
        let made: [CustomPlaylistGroup] = groups.map { name in
            let url = URL(string: "https://example.com/custom/\(name)")!
            return CustomPlaylistGroup(name: name, entries: [CustomPlaylistEntry(name: name, streamURL: url)])
        }
        return CustomPlaylist(name: "Playlist", groups: made)
    }

    private func addGroup(_ name: String, to playlists: CustomPlaylistManager) async {
        let playlist = CustomPlaylist(name: "Playlist")
        let group = CustomPlaylistGroup(name: name)
        let url = URL(string: "https://example.com/custom/\(name)")!
        let failures = [
            await playlists.saveNewPlaylist(playlist),
            await playlists.saveNewGroup(group, in: playlist.id),
            await playlists.saveNewEntry(CustomPlaylistEntry(name: name, streamURL: url), to: group.id, in: playlist.id),
        ]
        XCTAssertEqual(failures, [nil, nil, nil])
    }

    /// The store is written from an unawaited Task.
    private func waitForSavedEnabled(_ expected: Set<String>) async -> Set<String> {
        for _ in 0..<100 where await savedEnabled() != expected {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await savedEnabled()
    }

    private struct Offline: Error {}

    /// Holds its first caller until `open()`, so a test decides what happens during a load.
    @MainActor
    private final class Gate {
        let reached = XCTestExpectation(description: "loader reached")
        private var continuation: CheckedContinuation<Void, Never>?
        private var wasUsed = false

        func hold() async {
            guard !wasUsed else { return }
            wasUsed = true
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                reached.fulfill()
            }
        }

        func open() {
            continuation?.resume()
            continuation = nil
        }
    }

    /// One M3U account per key in `groups` and per name in `failing`, sorted by
    /// name, with one channel per group.
    private func makeManager(
        _ groups: [String: [String]], failing: [String] = [], playlists: CustomPlaylistManager? = nil
    ) -> ProviderManager {
        let playlists = playlists ?? CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in })
        let manager = ProviderManager(
            automaticallyLoad: false, customPlaylistManager: playlists, store: .inMemory()
        )
        manager.sxmChannelMatcher = { _, _ in }
        manager.providers = (Array(groups.keys) + failing).sorted().map(makeProvider)
        manager.providerChannelLoader = { provider in
            guard let names = groups[provider.name] else { throw Offline() }
            return names.map(Self.makeChannel)
        }
        return manager
    }

    private func makeProvider(_ name: String) -> Provider {
        let url = URL(string: "https://example.com/\(name).m3u")!
        return Provider(name: name, type: .m3u(url: url, epgURL: nil))
    }

    private static func makeChannel(_ group: String) -> Channel {
        let url = URL(string: "https://example.com/\(group)")!
        return Channel(id: "id-\(group)", name: group, streamURL: url, group: group)
    }

    private func waitForSavedFavorites(_ expected: [String]) async {
        for _ in 0..<200 {
            let saved = await savedFavorites()
            if saved == expected { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("The reordered favorites were never saved")
    }

    private func savedFavorites() async -> [String] {
        await persistence.loadOrDefault(from: favoritesFile, default: [])
    }

    private func savedEnabled() async -> Set<String> {
        let names: [String] = await persistence.loadOrDefault(from: enabledFile, default: [])
        // Without the entries about missing accounts, which are not group names.
        return Set(names.filter { !$0.hasPrefix("\u{0}") || $0 == ProviderManager.allGroupsHiddenMarker })
    }
}
