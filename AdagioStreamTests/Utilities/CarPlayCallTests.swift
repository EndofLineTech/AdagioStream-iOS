#if os(iOS)
import CarPlay
import XCTest
@testable import AdagioStream
@preconcurrency import VLCKitSPM

/// parity-ejz: the startup station and the reconnect resume never start while the phone rings or is on a call, also
/// when iOS sent no interruption (CarPlay launching the app cold, an idle app). One try per connection, as Android #148.
@MainActor
final class CarPlayCallTests: XCTestCase {
    private let player = AudioPlayerService.shared
    private let defaultsName = "carplay-call-tests"
    private let station = Channel(id: "a", name: "A", streamURL: URL(string: "http://127.0.0.1:9/a")!, providerName: "P")
    private var originalPlayer: VLCMediaPlayer!
    private var savedLastPlayedChannelID: Any?

    /// As NeverPlayedStopTests: a stub player, and the debounced start cancelled, so nothing reaches VLC.
    override func setUp() async throws {
        player.stopFromUser()
        AudioOutput.shared.noteInterruptionEnded()  // the call has to come from CallKit alone
        savedLastPlayedChannelID = UserDefaults.standard.object(forKey: "lastPlayedChannelID")
        LastPlayedItem.defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        originalPlayer = player.mediaPlayer
        player.mediaPlayer = StubPlayer()
    }

    override func tearDown() async throws {
        CarPlayTemplateManager.callActiveOverride = nil
        player.pendingPlayWorkItem?.cancel()
        player.pendingPlayWorkItem = nil
        player.stopFromUser()
        player.releaseReconnectGuard()
        player.mediaPlayer = originalPlayer
        player.error = nil
        await PersistenceService.shared.delete(Constants.StorageKeys.settings)
        UserDefaults(suiteName: defaultsName)?.removePersistentDomain(forName: defaultsName)
        LastPlayedItem.defaults = .standard
        UserDefaults.standard.set(savedLastPlayedChannelID, forKey: "lastPlayedChannelID")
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
