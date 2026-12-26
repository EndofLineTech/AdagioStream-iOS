import XCTest
@testable import AdagioStream

/// beads_mobilemusic-k2c8 / parity-t68.62: a chosen buffer survives relaunch; the old 2 s
/// default is bumped to 5 s only once; a value outside the range is clamped on load.
@MainActor
final class BufferSettingTests: XCTestCase {
    private let persistence = PersistenceService.shared
    private let settingsFile = "buffer-setting-tests-settings.json"
    private var previousBuffer: TimeInterval = 0

    override func setUp() async throws {
        previousBuffer = AudioPlayerService.shared.bufferDuration
        await persistence.delete(settingsFile, keepingCopy: false)
    }

    override func tearDown() async throws {
        await persistence.delete(settingsFile, keepingCopy: false)
        AudioPlayerService.shared.updateBufferDuration(previousBuffer)
    }

    private func launch() async -> SettingsViewModel {
        let manager = ProviderManager(
            automaticallyLoad: false, settingsFilename: settingsFile,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: .inMemory()
        )
        let viewModel = SettingsViewModel(
            audioPlayer: .shared, providerManager: manager, settingsFilename: settingsFile, automaticallyLoad: false
        )
        await viewModel.loadSettings()
        return viewModel
    }

    /// Settings saved by a build from before the migration flag existed.
    private func storeLegacy(buffer: TimeInterval) async throws {
        var settings = AppSettings.default
        settings.bufferDuration = buffer
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        object.removeValue(forKey: "hasCompletedBufferDefaultMigration")
        let data = try JSONSerialization.data(withJSONObject: object)
        try await persistence.save(JSONDecoder().decode(AppSettings.self, from: data), to: settingsFile)
    }

    private func stored() async throws -> AppSettings { try await persistence.load(from: settingsFile) }

    func testAChosenTwoSecondsSurvivesRelaunch() async throws {
        await launch().updateBufferDuration(2)
        for _ in 0..<2 {
            let viewModel = await launch()
            XCTAssertEqual(viewModel.settings.bufferDuration, 2)
            XCTAssertEqual(AudioPlayerService.shared.bufferDuration, 2)
        }
        let saved = try await stored()
        XCTAssertEqual(saved.bufferDuration, 2)
    }

    func testTheOldTwoSecondDefaultIsBumpedOnlyOnce() async throws {
        try await storeLegacy(buffer: 2)
        let first = await launch()
        XCTAssertEqual(first.settings.bufferDuration, 5)
        let migrated = try await stored()
        XCTAssertEqual(migrated.bufferDuration, 5)
        XCTAssertTrue(migrated.hasCompletedBufferDefaultMigration)

        await first.updateBufferDuration(2)
        let second = await launch()
        XCTAssertEqual(second.settings.bufferDuration, 2)
    }

    func testAnUpgradeAwayFromTheOldDefaultKeepsItsValue() async throws {
        try await storeLegacy(buffer: 8)
        let viewModel = await launch()
        XCTAssertEqual(viewModel.settings.bufferDuration, 8)
        let saved = try await stored()
        XCTAssertTrue(saved.hasCompletedBufferDefaultMigration)
    }

    func testAValueOutsideTheRangeIsClampedOnLoad() async throws {
        for (savedValue, loaded) in [(99.0, 15.0), (0.0, Constants.bufferDurationRange.lowerBound)] {
            var settings = AppSettings.default
            settings.bufferDuration = savedValue
            try await persistence.save(settings, to: settingsFile)
            let viewModel = await launch()
            XCTAssertEqual(viewModel.settings.bufferDuration, loaded)
            let saved = try await stored()
            XCTAssertEqual(saved.bufferDuration, loaded)
        }
    }

    func testNewInstallsNeedNoMigration() {
        XCTAssertTrue(AppSettings.default.hasCompletedBufferDefaultMigration)
        XCTAssertEqual(Constants.bufferDurationRange, 2...15)
    }
}
