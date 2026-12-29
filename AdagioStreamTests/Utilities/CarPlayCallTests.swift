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

    private let lastPlayedSuite = "CarPlayCallTests"

    override func setUp() async throws {
        await clearChannelFiles()
        UserDefaults(suiteName: lastPlayedSuite)?.removePersistentDomain(forName: lastPlayedSuite)
        LastPlayedItem.defaults = UserDefaults(suiteName: lastPlayedSuite)!
        player.stopFromUser()
        AudioOutput.shared.noteInterruptionEnded()  // the call has to come from CallKit alone
        started = []
    }

    override func tearDown() async throws {
        player.callActiveOverride = nil
        await PersistenceService.shared.delete(Constants.StorageKeys.settings)
        await clearChannelFiles()
        LastPlayedItem.defaults = .standard
        UserDefaults(suiteName: lastPlayedSuite)?.removePersistentDomain(forName: lastPlayedSuite)
    }

    /// As GroupPreferenceTests: another test's channel IDs or hidden groups would be taken for these.
    private func clearChannelFiles() async {
        await PersistenceService.shared.delete(Constants.StorageKeys.enabledGroups)
        await PersistenceService.shared.delete(Constants.StorageKeys.channelIDs)
        ChannelIDRecord.defaults.removeObject(forKey: ChannelIDRecord.ownerKey)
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
        let manager = try await connect(startup: true, resume: false, connectedAt: .now - CarPlayTemplateManager.carPlayResumeLimit)
        player.callActiveOverride = false
        await manager.loadSettings()
        XCTAssertEqual(started, [], "the channels came too late")
    }

    /// No network in the car: the channel load fails and lists nothing. A station that can't play doesn't hold up
    /// the book, as on Android, where a failed load counts as loaded.
    func testAFailedChannelLoadLetsALastPlayedBookResume() async throws {
        let manager = try await connect(startup: true, resume: false, channels: [])
        try await saveSettings(startup: "a", resume: .lastPlayed)
        LastPlayedItem.audiobook(id: "b").save()
        var books: [String] = []
        manager.carBookStartHook = { books.append($0) }
        player.callActiveOverride = false

        await manager.loadSettings()
        XCTAssertTrue(manager.startupStationCounts, "the channels may still come")
        XCTAssertEqual(books, [], "it waits for them")

        let providers = manager.providerManager
        providers.providers = [Self.account, Self.books]  // a book plays only with its kind of account, as Android
        providers.providerChannelLoader = { _ in throw URLError(.notConnectedToInternet) }
        await providers.loadChannels()
        XCTAssertNotNil(providers.channelLoadError)
        XCTAssertEqual(providers.visibleChannels, [])
        XCTAssertFalse(manager.startupStationCounts)
        await manager.loadSettings()  // as the $channels sink, which the load publishes to
        XCTAssertEqual(books, ["b"])
        XCTAssertEqual(started, [])
    }

    /// Before the first unlock the accounts can't be read: the load that lists only the custom playlists is no
    /// channel load, and the station may still come once they can (review of #103).
    func testALockedStartDoesNotCountAsLoaded() async throws {
        struct Locked: Error {}
        let manager = try await connect(
            startup: true, resume: false, channels: [], store: ProviderStore(read: { throw Locked() }, save: { _ in })
        )
        XCTAssertEqual(manager.providerManager.accountsProblem, .locked)
        await manager.providerManager.loadChannelsWithoutProviders()
        await manager.loadSettings()
        XCTAssertTrue(manager.startupStationCounts)
    }

    /// Hidden (its group is off) and missing (not in the list at all) are both none once the channels are in.
    func testAHiddenAndAMissingStartupStationBothCountAsNone() async throws {
        let manager = try await connect(startup: false, resume: false, channels: [])
        let providers = manager.providerManager
        providers.providers = [Self.account]
        providers.providerChannelLoader = { _ in
            ["A", "B"].map { Channel(id: $0, name: $0, streamURL: URL(string: "http://127.0.0.1:9/\($0)")!, group: $0) }
        }
        await providers.loadChannels()
        let listed = try XCTUnwrap(providers.visibleChannels.first { $0.group == "A" }).id

        try await saveSettings(startup: listed, resume: .off)
        await manager.loadSettings()
        XCTAssertTrue(manager.startupStationCounts, "listed")

        await providers.toggleGroupEnabled("A")
        XCTAssertNil(providers.channel(savedAs: listed))
        XCTAssertFalse(providers.visibleChannels.isEmpty)
        XCTAssertFalse(manager.startupStationCounts, "hidden")

        await providers.toggleGroupEnabled("A")
        try await saveSettings(startup: "missing", resume: .off)
        await manager.loadSettings()
        XCTAssertFalse(manager.startupStationCounts, "missing")
    }

    // MARK: - An account retried at load (beads_mobilemusic-36v8, as Android #210)

    private static let accountA = Provider(name: "A", type: .m3u(url: URL(string: "https://example.com/a.m3u")!, epgURL: nil))
    private static let accountB = Provider(name: "B", type: .m3u(url: URL(string: "https://example.com/b.m3u")!, epgURL: nil))
    private var aCalls = 0
    private var release = false
    private var aStaysDown = false

    /// Accounts A and B loaded once; returns the IDs of their channels.
    private func loadAB(_ providers: ProviderManager) async throws -> (a: String, b: String) {
        providers.channelRetryDelay = .zero
        providers.providers = [Self.accountA, Self.accountB]
        providers.providerChannelLoader = { [unowned self] provider in
            if provider.name == "A", aCalls > 0 {
                aCalls += 1
                if aCalls == 2 { throw URLError(.cannotConnectToHost) }
                while !release { try await Task.sleep(nanoseconds: 5_000_000) }
                if aStaysDown { throw URLError(.cannotConnectToHost) }
            }
            let name = provider.name
            return [Channel(id: name, name: name, streamURL: URL(string: "http://127.0.0.1:9/\(name)")!, group: name)]
        }
        await providers.loadChannels()
        let a = try XCTUnwrap(providers.visibleChannels.first { $0.name == "A" }).id
        let b = try XCTUnwrap(providers.visibleChannels.first { $0.name == "B" }).id
        aCalls = 1 // the next load finds A down
        return (a, b)
    }

    /// Starts a load with A down; returns once B's channel is shown and A waits for its retry.
    private func loadUntilRetry(_ providers: ProviderManager) async throws -> Task<Void, Never> {
        let load = Task { await providers.loadChannels() }
        for _ in 0..<400 where !(providers.isRetryingAccounts && providers.visibleChannels.map(\.name) == ["B"]) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(providers.isRetryingAccounts)
        return load
    }

    func testAStartupStationOfAHealthyAccountStartsDuringTheRetry() async throws {
        let manager = try await connect(startup: false, resume: false, channels: [])
        let ids = try await loadAB(manager.providerManager)
        try await saveSettings(startup: ids.b, resume: .off)
        player.callActiveOverride = false
        let load = try await loadUntilRetry(manager.providerManager)
        await manager.loadSettings()  // as the $channels sink
        XCTAssertEqual(started, [ids.b])
        release = true
        await load.value
    }

    func testAStartupStationOfTheRetriedAccountWaitsAndStartsWhenItLoads() async throws {
        let manager = try await connect(startup: false, resume: false, channels: [])
        let ids = try await loadAB(manager.providerManager)
        try await saveSettings(startup: ids.a, resume: .off)
        player.callActiveOverride = false
        let load = try await loadUntilRetry(manager.providerManager)
        await manager.loadSettings()
        XCTAssertEqual(started, [], "it waits for the retry")
        XCTAssertTrue(manager.startupStationCounts)

        release = true
        await load.value
        await manager.loadSettings()
        XCTAssertEqual(started, [ids.a])
    }

    func testAStartupStationWhoseRetryFailsGivesUpThenForGood() async throws {
        let manager = try await connect(startup: false, resume: false, channels: [])
        let ids = try await loadAB(manager.providerManager)
        try await saveSettings(startup: ids.a, resume: .off)
        player.callActiveOverride = false
        aStaysDown = true
        let load = try await loadUntilRetry(manager.providerManager)
        await manager.loadSettings()
        release = true
        await load.value
        await manager.loadSettings()
        XCTAssertEqual(started, [])
        XCTAssertFalse(manager.startupStationCounts)

        aStaysDown = false
        aCalls = 0 // A healthy again
        await manager.providerManager.loadChannels()
        await manager.loadSettings()
        XCTAssertEqual(started, [], "never later in the session")
    }

    func testAResumeOfTheRetriedAccountWaitsAndStartsWhenItLoads() async throws {
        let manager = try await connect(startup: false, resume: false, channels: [])
        let ids = try await loadAB(manager.providerManager)
        try await saveSettings(startup: nil, resume: .specific, specific: CarPlayResumeChannel(channelID: ids.a, providerName: "A"))
        player.callActiveOverride = false
        let load = try await loadUntilRetry(manager.providerManager)
        await manager.loadSettings()
        XCTAssertEqual(started, [], "it waits for the retry")

        release = true
        await load.value
        await manager.loadSettings()
        XCTAssertEqual(started, [ids.a])
    }

    func testAResumeWhoseRetryFailsGivesUpThenForGood() async throws {
        let manager = try await connect(startup: false, resume: false, channels: [])
        let ids = try await loadAB(manager.providerManager)
        try await saveSettings(startup: nil, resume: .specific, specific: CarPlayResumeChannel(channelID: ids.a, providerName: "A"))
        player.callActiveOverride = false
        aStaysDown = true
        let load = try await loadUntilRetry(manager.providerManager)
        await manager.loadSettings()
        release = true
        await load.value
        await manager.loadSettings()
        XCTAssertEqual(started, [])

        aStaysDown = false
        aCalls = 0
        await manager.providerManager.loadChannels()
        await manager.loadSettings()
        XCTAssertEqual(started, [], "never later in the session")
    }

    private static let account = Provider(name: "P", type: .m3u(url: URL(string: "https://example.com/p.m3u")!, epgURL: nil))
    private static let books = Provider(name: "B", type: .audiobookshelf(host: URL(string: "http://abs.example")!, username: "bob", password: "pw"))

    private func saveSettings(
        startup: String?, resume: CarPlayReconnectResume, specific: CarPlayResumeChannel? = nil
    ) async throws {
        var settings = AppSettings.default
        settings.startupStreamID = startup
        settings.carPlayReconnectResume = resume
        settings.carPlayReconnectSpecificChannel = specific
        try await PersistenceService.shared.save(settings, to: Constants.StorageKeys.settings)
    }

    /// A manager as a car connects, with the accounts and channels loaded. The class has no public initializer.
    private func connect(
        startup: Bool, resume: Bool, channels: [Channel]? = nil, connectedAt: ContinuousClock.Instant = .now,
        store: ProviderStore? = nil
    ) async throws -> CarPlayTemplateManager {
        var settings = AppSettings.default
        settings.startupStreamID = startup ? station.id : nil
        settings.carPlayReconnectResume = resume ? .specific : .off
        settings.carPlayReconnectSpecificChannel = CarPlayResumeChannel(channelID: station.id, providerName: "P")
        try await PersistenceService.shared.save(settings, to: Constants.StorageKeys.settings)
        let providers = ProviderManager(
            automaticallyLoad: false,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: store ?? .inMemory()
        )
        await providers.loadProviders()
        providers.channels = channels ?? [station]
        let type: NSObject.Type = CPInterfaceController.self
        let controller: CPInterfaceController = try XCTUnwrap(type.init() as? CPInterfaceController)
        let manager = CarPlayTemplateManager(
            interfaceController: controller, audioPlayer: player, providerManager: providers, connectedAt: connectedAt
        )
        manager.carStartHook = { [weak self] in self?.started.append($0.id) }
        return manager
    }
}
#endif
