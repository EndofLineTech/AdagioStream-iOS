#if os(iOS)
import CarPlay
import GRDB
import XCTest
@testable import AdagioStream

/// beads_mobilemusic-zzfn: what CarPlay needs after a start before the first unlock.
@MainActor
final class LockedStartTests: XCTestCase {
    private let settingsFile = Constants.StorageKeys.settings
    private let unlocked = UIApplication.protectedDataDidBecomeAvailableNotification

    override func tearDown() async throws { await PersistenceService.shared.delete(settingsFile) }

    func testCarPlayReadsItsSettingsAgainAfterTheUnlock() async throws {
        var stored = AppSettings.default
        stored.startupStreamID = "c"
        stored.carPlayReconnectResume = .lastPlayed
        try await PersistenceService.shared.save(stored, to: settingsFile)
        let url = await PersistenceService.shared.baseDirectoryURL().appendingPathComponent(settingsFile)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        let manager = try makeCarPlayManager()
        await manager.loadSettings()
        XCTAssertNil(manager.startupStreamID)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        NotificationCenter.default.post(name: unlocked, object: nil)
        await waitUntil { manager.startupStreamID != nil }
        XCTAssertEqual(manager.startupStreamID, "c")
        XCTAssertEqual(manager.carPlayReconnectResume, .lastPlayed)
    }

    func testDownloadsAppearOnceTheirDatabaseCanBeOpened() async throws {
        let database = try DatabaseQueue()
        let record = DownloadRecord(
            id: "t1", status: .completed, localPath: "t1.mp3", resumeOffset: 0, error: nil, createdAt: 1, updatedAt: 1
        )
        try NavidromeStore(writer: database).upsert(download: record)
        var isLocked = true
        var opens = 0
        let store = NavidromeStore(open: {
            opens += 1
            if isLocked { throw DatabaseError(resultCode: .SQLITE_CANTOPEN) }
            return database
        })
        let manager = DownloadManager(store: store)
        XCTAssertTrue(manager.downloads.isEmpty)
        XCTAssertEqual(opens, 1, "nothing is read or reconciled before the database is open")

        isLocked = false
        NotificationCenter.default.post(name: unlocked, object: nil)
        await waitUntil { !manager.downloads.isEmpty }
        XCTAssertEqual(manager.downloads.map(\.id), ["t1"])
    }

    /// Counted in looks, not by the clock: the unlock wakes every reader in the process, and a
    /// busy runner can hold the main actor for seconds while the reload is queued behind them.
    /// A clock runs out during that stall; a look is only spent when the main actor is free.
    private func waitUntil(_ isDone: () -> Bool, line: UInt = #line) async {
        for _ in 0..<3000 {
            if isDone() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("not read again after the unlock", line: line)
    }

    /// The class has no public initializer; this one is never connected to a car.
    private func makeCarPlayManager() throws -> CarPlayTemplateManager {
        let type: NSObject.Type = CPInterfaceController.self
        let controller: CPInterfaceController = try XCTUnwrap(type.init() as? CPInterfaceController)
        let providers = ProviderManager(
            automaticallyLoad: false,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: .inMemory()
        )
        return CarPlayTemplateManager(interfaceController: controller, audioPlayer: .shared, providerManager: providers)
    }
}
#endif
