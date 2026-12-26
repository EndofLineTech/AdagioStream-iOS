#if os(iOS)
import CarPlay
import XCTest
@testable import AdagioStream

/// parity-ejz: the startup station and the reconnect resume never start while the phone rings or is on a call, also
/// when iOS sent no interruption (CarPlay launching the app cold, an idle app). One try per connection, as Android #148.
/// Stops at the start decision (`carStartHook`): no player, audio session or CarPlay screen is touched, as the manager
/// here has no car behind it.
@MainActor
final class CarPlayCallTests: XCTestCase {
    private let player = AudioPlayerService.shared
    private let station = Channel(id: "a", name: "A", streamURL: URL(string: "http://127.0.0.1:9/a")!, providerName: "P")
    private var started: [String] = []

    override func setUp() async throws {
        player.stopFromUser()
        AudioOutput.shared.noteInterruptionEnded()  // the call has to come from CallKit alone
        started = []
    }

    override func tearDown() async throws {
        player.callActiveOverride = nil
        await PersistenceService.shared.delete(Constants.StorageKeys.settings)
    }

    func testNoStartupStationDuringACallAndNotWhenItEnds() async throws {
        let manager = try await connect(startup: true, resume: false)
        player.callActiveOverride = true
        await manager.loadSettings()
        XCTAssertEqual(started, [], "during the call")
        player.callActiveOverride = false
        await manager.loadSettings()
        XCTAssertEqual(started, [], "the try is used up")
    }

    func testNoReconnectResumeDuringACallAndNotWhenItEnds() async throws {
        let manager = try await connect(startup: false, resume: true)
        player.callActiveOverride = true
        await manager.loadSettings()
        XCTAssertEqual(started, [], "during the call")
        player.callActiveOverride = false
        await manager.loadSettings()
        XCTAssertEqual(started, [], "the try is used up")
    }

    func testWithNoCallTheStartupStationStarts() async throws {
        let manager = try await connect(startup: true, resume: false)
        player.callActiveOverride = false
        await manager.loadSettings()
        XCTAssertEqual(started, ["a"])
    }

    func testWithNoCallTheReconnectResumeStarts() async throws {
        let manager = try await connect(startup: false, resume: true)
        player.callActiveOverride = false
        await manager.loadSettings()
        XCTAssertEqual(started, ["a"])
    }

    // MARK: - Startup station: soon or not at all (beads_mobilemusic-zwct, as Android #147)

    func testTheStartupStationDoesNotStartFrom20SecondsOn() async throws {
        let manager = try await connect(startup: true, resume: false)
        player.callActiveOverride = false
        manager.carPlayConnectedAt = .now - CarPlayTemplateManager.carPlayResumeLimit
        await manager.loadSettings()
        XCTAssertEqual(started, [], "the channels came too late")
        manager.carPlayConnectedAt = .now
        await manager.loadSettings()
        XCTAssertEqual(started, [], "the try is used up")
    }

    /// A hidden or missing station is none, as on Android: once the channels are in, a book doesn't wait for them.
    func testAHiddenOrMissingStartupStationCountsAsNone() async throws {
        let manager = try await connect(startup: true, resume: false, channels: [])
        await manager.loadSettings()
        XCTAssertTrue(manager.startupStationCounts, "the channels may still come")
        manager.providerManager.updateRawChannelGroupInventory(providerChannels: [], loadSucceeded: true)
        XCTAssertFalse(manager.startupStationCounts, "loaded, and it isn't listed")
        manager.providerManager.channels = [station]
        XCTAssertTrue(manager.startupStationCounts)
    }

    /// A manager as a car connects, with the accounts and channels loaded. The class has no public initializer.
    private func connect(startup: Bool, resume: Bool, channels: [Channel]? = nil) async throws -> CarPlayTemplateManager {
        var settings = AppSettings.default
        settings.startupStreamID = startup ? station.id : nil
        settings.carPlayReconnectResume = resume ? .specific : .off
        settings.carPlayReconnectSpecificChannel = CarPlayResumeChannel(channelID: station.id, providerName: "P")
        try await PersistenceService.shared.save(settings, to: Constants.StorageKeys.settings)
        let providers = ProviderManager(
            automaticallyLoad: false,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: .inMemory()
        )
        await providers.loadProviders()
        providers.channels = channels ?? [station]
        let type: NSObject.Type = CPInterfaceController.self
        let controller: CPInterfaceController = try XCTUnwrap(type.init() as? CPInterfaceController)
        let manager = CarPlayTemplateManager(interfaceController: controller, audioPlayer: player, providerManager: providers)
        manager.carStartHook = { [weak self] in self?.started.append($0.id) }
        return manager
    }
}
#endif
