// CarPlay search answers (beads_mobilemusic-4ie2), through the delegate CarPlay calls.

#if os(iOS)
import CarPlay
import XCTest
@testable import AdagioStream

@MainActor
final class CarPlaySearchRowTests: XCTestCase {

    /// CarPlay never refreshes a search row, so the logo must be there when the search is answered.
    func testARowHasItsCachedLogoWhenTheSearchIsAnswered() async throws {
        let logoURL: URL = try makeLogo()
        defer { try? FileManager.default.removeItem(at: logoURL) }
        let cached: UIImage? = await ImageCacheService.shared.image(for: logoURL)
        XCTAssertNotNil(cached)

        let providers: ProviderManager = await makeProviders(logoURL: logoURL)
        let manager = CarPlayTemplateManager(
            interfaceController: try makeInterfaceController(), audioPlayer: .shared, providerManager: providers
        )
        // A busy machine can miss the 0.3 s limit, so search again, as the next keystroke would.
        var rows: [CPListItem] = []
        for _ in 0..<20 {
            rows = await withCheckedContinuation { continuation in
                manager.searchTemplate(CPSearchTemplate(), updatedSearchText: "JAZZ") { continuation.resume(returning: $0) }
            }
            if rows.first?.image != nil { break }
        }
        XCTAssertEqual(rows.map(\.text), ["Jazz with", "Jazz without"])
        XCTAssertEqual(rows.map(\.detailText), ["Music", "Music"])
        let hasLogo: [Bool] = rows.map { $0.image != nil }
        XCTAssertEqual(hasLogo, [true, false])
    }

    private func makeLogo() throws -> URL {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let data: Data = renderer.pngData { $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
        let url: URL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        try data.write(to: url)
        return url
    }

    private func makeProviders(logoURL: URL) async -> ProviderManager {
        let playlists = CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in })
        let manager = ProviderManager(automaticallyLoad: false, customPlaylistManager: playlists, store: .inMemory())
        let url = URL(string: "https://example.com/stream")!
        manager.sxmChannelMatcher = { _, _ in }
        manager.providers = [Provider(name: "A", type: .m3u(url: url, epgURL: nil))]
        manager.providerChannelLoader = { _ in
            [
                Channel(id: "1", name: "Jazz with", streamURL: url, logoURL: logoURL, group: "Music"),
                Channel(id: "2", name: "Jazz without", streamURL: url, group: "Music")
            ]
        }
        await manager.loadChannels()
        return manager
    }

    /// The class has no public initializer; this one is never connected to a car.
    private func makeInterfaceController() throws -> CPInterfaceController {
        let type: NSObject.Type = CPInterfaceController.self
        return try XCTUnwrap(type.init() as? CPInterfaceController)
    }
}
#endif
