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
    }

    func testUserCanStillRemoveAFavoriteGroup() async throws {
        try await persistence.save(["A1", "B1"], to: favoritesFile)
        let manager = makeManager(["B": ["B1"]], failing: ["A"])
        await manager.loadChannels()
        await manager.toggleGroupFavorite("B1")
        let saved = await savedFavorites()
        XCTAssertEqual(saved, ["A1"])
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

    private func savedFavorites() async -> [String] {
        await persistence.loadOrDefault(from: favoritesFile, default: [])
    }
}
