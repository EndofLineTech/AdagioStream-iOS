#if os(iOS)
import CarPlay
import XCTest
@testable import AdagioStream

/// parity-ejz: the startup station and the reconnect resume never start while the phone rings or is on a call, also
/// when iOS sent no interruption (CarPlay launching the app cold, an idle app). One try per connection, as Android #148.
@MainActor
final class CarPlayCallTests: XCTestCase {
    private let player = AudioPlayerService.shared
    private let defaultsName = "carplay-call-tests"
    private let station = Channel(id: "a", name: "A", streamURL: URL(string: "http://127.0.0.1:9/a")!, providerName: "P")

    override func setUp() async throws {
        LastPlayedItem.defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        player.stopFromUser()
        XCTAssertFalse(AudioOutput.shared.isInterrupted, "the call has to come from CallKit alone")
    }

    override func tearDown() async throws {
        CarPlayTemplateManager.callActiveOverride = nil
        player.stopFromUser()
        await PersistenceService.shared.delete(Constants.StorageKeys.settings)
        UserDefaults(suiteName: defaultsName)?.removePersistentDomain(forName: defaultsName)
        LastPlayedItem.defaults = .standard
    }

    func testNoStartupStationDuringACallAndNotWhenItEnds() async throws {
        let manager = try await connect(startup: true, resume: false)
        CarPlayTemplateManager.callActiveOverride = true
        await manager.loadSettings()
        XCTAssertNil(player.currentChannel, "during the call")
        CarPlayTemplateManager.callActiveOverride = false
        await manager.loadSettings()
        XCTAssertNil(player.currentChannel, "the try is used up")
    }

    func testNoReconnectResumeDuringACallAndNotWhenItEnds() async throws {
        let manager = try await connect(startup: false, resume: true)
        CarPlayTemplateManager.callActiveOverride = true
        await manager.loadSettings()
        XCTAssertNil(player.currentChannel, "during the call")
        CarPlayTemplateManager.callActiveOverride = false
        await manager.loadSettings()
        XCTAssertNil(player.currentChannel, "the try is used up")
    }

    func testWithNoCallTheStartupStationStarts() async throws {
        let manager = try await connect(startup: true, resume: false)
        CarPlayTemplateManager.callActiveOverride = false
        await manager.loadSettings()
        XCTAssertEqual(player.currentChannel?.id, "a")
    }

    func testWithNoCallTheReconnectResumeStarts() async throws {
        let manager = try await connect(startup: false, resume: true)
        CarPlayTemplateManager.callActiveOverride = false
        await manager.loadSettings()
        XCTAssertEqual(player.currentChannel?.id, "a")
    }

    /// A manager as a car connects, with the accounts and channels loaded. The class has no public initializer.
    private func connect(startup: Bool, resume: Bool) async throws -> CarPlayTemplateManager {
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
        providers.channels = [station]
        let type: NSObject.Type = CPInterfaceController.self
        let controller: CPInterfaceController = try XCTUnwrap(type.init() as? CPInterfaceController)
        return CarPlayTemplateManager(interfaceController: controller, audioPlayer: player, providerManager: providers)
    }
}
#endif
