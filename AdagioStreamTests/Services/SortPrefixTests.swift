import XCTest
@testable import AdagioStream

/// parity-efn (beads_mobilemusic-hgfa): channels sort by their name without a sort prefix, the prefix matched
/// case ignored, as Android's AccountManager.strippedName. Order only: IDs and names stay as they are.
@MainActor
final class SortPrefixTests: XCTestCase {
    private let settingsFile = "sort-prefix-tests-settings.json"

    override func setUp() async throws { await PersistenceService.shared.delete(settingsFile, keepingCopy: false) }
    override func tearDown() async throws { await PersistenceService.shared.delete(settingsFile, keepingCopy: false) }

    private func manager(_ names: [String]) async -> ProviderManager {
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: settingsFile,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: .inMemory())
        manager.sxmChannelMatcher = { _, _ in }
        manager.providerChannelLoader = { _ in
            names.enumerated().map { index, name in
                Channel(id: "id\(index)", name: name, streamURL: URL(string: "https://example.com/\(index)")!, group: "G")
            }
        }
        manager.providers = [Provider(name: "A", type: .m3u(url: URL(string: "https://example.com/a.m3u")!, epgURL: nil))]
        await manager.loadChannels()
        return manager
    }

    private func names(_ manager: ProviderManager) -> [String] { manager.sortedVisibleGroups.flatMap(\.channels).map(\.name) }

    func testAlphabeticalSortIgnoresPrefixesWhateverTheirCase() async {
        let manager = await manager(["Radio: Zed", "radio: Alpha", "Mike", "TV: beta"])
        let ids = Set(manager.channels.map(\.id))
        manager.channelSortOrder = .alphabetical
        manager.rebuildVisibleGroups()
        XCTAssertEqual(names(manager), ["radio: Alpha", "TV: beta", "Mike", "Radio: Zed"])
        XCTAssertEqual(Set(manager.channels.map(\.id)), ids)
    }

    func testNaturalSortIgnoresPrefixes() async {
        let manager = await manager(["Radio: 10", "9 Lives", "Radio: 2"])
        manager.channelSortOrder = .natural
        manager.rebuildVisibleGroups()
        XCTAssertEqual(names(manager), ["Radio: 2", "9 Lives", "Radio: 10"])
    }

    /// The settings screen trims what is typed, so "Radio:" leaves the space before the name.
    func testATrimmedPrefixAlsoSkipsTheSpaceAfterIt() async {
        let manager = await manager(["Radio: Zed", "Radio:  Alpha", "Bravo"])
        manager.sortPrefixes = ["Radio:"]
        manager.channelSortOrder = .alphabetical
        manager.rebuildVisibleGroups()
        XCTAssertEqual(names(manager), ["Radio:  Alpha", "Bravo", "Radio: Zed"])
    }

    func testChangingThePrefixesInSettingsResortsTheList() async {
        let manager = await manager(["Radio: Alpha", "Mike"])
        let model = SettingsViewModel(audioPlayer: .shared, providerManager: manager, settingsFilename: settingsFile, automaticallyLoad: false)
        await model.loadSettings()
        await model.updateChannelSortOrder(.alphabetical, providerManager: manager)
        XCTAssertEqual(names(manager), ["Radio: Alpha", "Mike"])
        await model.updateSortPrefixes([], providerManager: manager)
        XCTAssertEqual(names(manager), ["Mike", "Radio: Alpha"])
        XCTAssertEqual(model.settings.sortPrefixes, [])
        await model.updateSortPrefixes(["radio:"], providerManager: manager)
        XCTAssertEqual(names(manager), ["Radio: Alpha", "Mike"])
        XCTAssertEqual(manager.sortPrefixes, ["radio:"])
    }

    func testCarPlayIndexMatchesPrefixesWhateverTheirCase() {
        let buckets = CarPlayTemplateManager.letterIndexBuckets(for: ["radio: Jazz"], sortPrefixes: ["Radio: "])
        XCTAssertEqual(buckets.map(\.letter), ["J"])
    }
}
