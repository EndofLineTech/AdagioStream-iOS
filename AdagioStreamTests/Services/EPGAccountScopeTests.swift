import XCTest
@testable import AdagioStream

/// beads_mobilemusic-88vt: EPG entries are stored per provider. A channel reads
/// its own provider's entries first, then the shared bare-id entries (first
/// provider in list order wins; never last-download-wins).
final class EPGAccountScopeTests: XCTestCase {

    private let a = UUID()
    private let b = UUID()

    private func entry(_ title: String) -> EPGEntry {
        EPGEntry(channelID: "ch", title: title, start: Date(), end: Date().addingTimeInterval(3600))
    }

    private func channel(provider: UUID?, epg: String? = "ch") -> Channel {
        Channel(
            id: "1", name: "News", streamURL: URL(string: "https://example.com/1")!,
            epgChannelID: epg, providerID: provider
        )
    }

    private func titles(_ e: [EPGEntry]?) -> [String]? { e?.map(\.title) }

    func testTwoAccountsSharingAnEPGIDKeepTheirOwnEntries() {
        let merged = ProviderManager.mergedEPG(
            [a: ["ch": [entry("A show")]], b: ["ch": [entry("B show")]]], order: [a, b]
        )
        XCTAssertEqual(titles(merged.entries(for: channel(provider: a))), ["A show"])
        XCTAssertEqual(titles(merged.entries(for: channel(provider: b))), ["B show"])
    }

    func testMergedMapHoldsNoProgrammesForUnrelatedBareIDs() {
        let merged = ProviderManager.mergedEPG([a: ["x": [entry("X")]]], order: [a])
        XCTAssertNil(merged.entries(for: channel(provider: b)))
    }

    func testChannelWithoutProviderReadsSharedEntries() {
        let merged = ProviderManager.mergedEPG([a: ["ch": [entry("A show")]]], order: [a])
        XCTAssertEqual(titles(merged.entries(for: channel(provider: nil))), ["A show"])
    }

    func testM3UChannelWithoutEPGURLReadsXtreamData() {
        // b is an M3U account with no guide at all; a is an Xtream account.
        let merged = ProviderManager.mergedEPG([a: ["ch": [entry("Xtream show")]], b: [:]], order: [b, a])
        XCTAssertEqual(titles(merged.entries(for: channel(provider: b))), ["Xtream show"])
    }

    func testSecondAccountWithEmptyGuideBorrowsTheFirst() {
        let merged = ProviderManager.mergedEPG([a: ["ch": [entry("A show")]], b: ["ch": []]], order: [a, b])
        XCTAssertEqual(titles(merged.entries(for: channel(provider: b))), ["A show"])
    }

    func testSharedWinnerFollowsListOrderNotLoadOrder() {
        let data = [a: ["ch": [entry("A show")]], b: ["ch": [entry("B show")]]]
        let sharedAB = ProviderManager.mergedEPG(data, order: [a, b])["ch"]?.map(\.title)
        let sharedBA = ProviderManager.mergedEPG(data, order: [b, a])["ch"]?.map(\.title)
        XCTAssertEqual(sharedAB, ["A show"])
        XCTAssertEqual(sharedBA, ["B show"])
        // dictionary insertion order must not matter
        var reversed: [UUID: [String: [EPGEntry]]] = [:]
        reversed[b] = data[b]; reversed[a] = data[a]
        XCTAssertEqual(ProviderManager.mergedEPG(reversed, order: [a, b])["ch"]?.map(\.title), ["A show"])
    }

    func testEntriesFromProvidersOutsideTheListAreDropped() {
        let merged = ProviderManager.mergedEPG([a: ["ch": [entry("gone")]]], order: [b])
        XCTAssertTrue(merged.isEmpty)
    }

    // MARK: - ProviderManager state

    @MainActor
    func testSetRemoveAndDisableLeaveNoStaleEntries() {
        let manager = ProviderManager(automaticallyLoad: false)
        manager.providers = [
            Provider(id: a, name: "A", type: .subsonic(host: URL(string: "http://h")!, username: "u", password: "p")),
            Provider(id: b, name: "B", type: .subsonic(host: URL(string: "http://h")!, username: "u", password: "p")),
        ]
        manager.setEPG(["ch": [entry("A show")]], for: a)
        manager.setEPG(["ch": [entry("B show")]], for: b)
        XCTAssertEqual(manager.epgData["ch"]?.map(\.title), ["A show"])

        // refresh replaces, never accumulates
        manager.setEPG(["other": [entry("New")]], for: a)
        XCTAssertEqual(manager.epgData["ch"]?.map(\.title), ["B show"])

        manager.providers[1].isEnabled = false
        manager.pruneEPG()
        XCTAssertNil(manager.epgData["ch"])
        XCTAssertNil(manager.epgData["\(b.uuidString):ch"])

        manager.removeEPG(for: a)
        XCTAssertTrue(manager.epgData.isEmpty)
    }

    @MainActor
    func testEPGForUnknownProviderIsIgnored() {
        let manager = ProviderManager(automaticallyLoad: false)
        manager.setEPG(["ch": [entry("x")]], for: UUID())
        XCTAssertTrue(manager.epgData.isEmpty)
    }

    // MARK: - Channel decoding

    func testChannelDecodesStoredDataWithoutProviderID() throws {
        let json = #"{"id":"1","name":"N","streamURL":"https://e.com/1","group":"G","epgChannelID":"ch"}"#
        let ch = try JSONDecoder().decode(Channel.self, from: Data(json.utf8))
        XCTAssertNil(ch.providerID)
        XCTAssertEqual(ch.epgChannelID, "ch")
    }

    func testChannelProviderIDRoundTrips() throws {
        let original = channel(provider: a)
        let decoded = try JSONDecoder().decode(Channel.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.providerID, a)
    }
}
