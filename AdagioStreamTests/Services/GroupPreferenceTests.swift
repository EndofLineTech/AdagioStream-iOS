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
    override func tearDown() async throws {
        await clearFiles()
        // The tests below save their example accounts to the simulator's Keychain.
        KeychainService.delete(for: Constants.StorageKeys.providers)
    }

    private func clearFiles() async {
        await persistence.delete(Constants.StorageKeys.favoriteGroups)
        await persistence.delete(Constants.StorageKeys.enabledGroups)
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

    // MARK: - Helpers

    private struct Offline: Error {}

    /// One M3U account per key in `groups` and per name in `failing`, sorted by
    /// name, with one channel per group.
    private func makeManager(_ groups: [String: [String]], failing: [String] = []) -> ProviderManager {
        let playlists = CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in })
        let manager = ProviderManager(automaticallyLoad: false, customPlaylistManager: playlists)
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
        return Set(names)
    }
}
