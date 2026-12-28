import XCTest
@testable import AdagioStream

/// parity-nhb (Android's deleteAllData): a Delete All step that fails is reported, every other step still runs, and
/// the retry runs them all again.
@MainActor
final class DataDeletionErrorTests: XCTestCase {
    private let persistence = PersistenceService.shared

    /// A folder that can't be emptied stands where the favorites file goes: its delete fails.
    /// The Keychain step is stubbed: CI builds unsigned, where every Keychain delete fails (-34018) and the
    /// retry could never finish. `testTheKeychainReportsAFailedDelete` covers that step.
    func testAFailedStepIsReportedTheRestStillRunsAndTheRetryFinishes() async throws {
        let base = await persistence.baseDirectoryURL()
        let favorites = base.appendingPathComponent(Constants.StorageKeys.favorites)
        let locked = favorites.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: locked.appendingPathComponent("file"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: favorites)
        }
        let setAside = base.appendingPathComponent("parity-nhb.unreadable")
        try Data("x".utf8).write(to: setAside)

        let deleted = await deleteAll()
        XCTAssertFalse(deleted, "a failed step is never reported as done")
        XCTAssertFalse(FileManager.default.fileExists(atPath: setAside.path), "the later steps still ran")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        let retried = await deleteAll()
        XCTAssertTrue(retried)
        XCTAssertFalse(FileManager.default.fileExists(atPath: favorites.path))
    }

    /// beads_mobilemusic-d5wz (as Android): a download that can't be deleted is a failed step; the retry finishes.
    func testADownloadThatCanNotBeDeletedIsReportedAndTheRetryFinishes() async throws {
        let locked = DownloadManager.downloadsDirectory().appendingPathComponent("d5wz-locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: locked.appendingPathComponent("track.mp3"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: locked)
        }
        let setAside = await persistence.baseDirectoryURL().appendingPathComponent("d5wz.unreadable")
        try Data("x".utf8).write(to: setAside)

        let deleted = await deleteAll()
        XCTAssertFalse(deleted, "a download left behind is never reported as done")
        XCTAssertFalse(FileManager.default.fileExists(atPath: setAside.path), "the later steps still ran")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        let retried = await deleteAll()
        XCTAssertTrue(retried)
        XCTAssertFalse(FileManager.default.fileExists(atPath: locked.path))
    }

    /// No downloads folder at all is nothing to delete: done, not a failure.
    func testAMissingDownloadsFolderCountsAsDeleted() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("d5wz-\(UUID().uuidString)")
        XCTAssertTrue(DownloadManager.empty(missing))
    }

    /// The progress queue's file that can't be removed is a failed step too.
    func testTheProgressQueueReportsAFileItCouldNotRemove() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("parity-nhb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("queue.json")
        try Data("[]".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let deleted = await ABSProgressSyncQueue(fileURL: file).deleteAll()
        XCTAssertFalse(deleted)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        let retried = await ABSProgressSyncQueue(fileURL: file).deleteAll()
        XCTAssertTrue(retried)
    }

    /// Only "deleted" and "there was nothing" count as done for the Keychain.
    func testTheKeychainReportsAFailedDelete() {
        XCTAssertTrue(KeychainService.deleteAll { _ in errSecSuccess })
        XCTAssertTrue(KeychainService.deleteAll { _ in errSecItemNotFound })
        XCTAssertFalse(KeychainService.deleteAll { _ in errSecInteractionNotAllowed })
    }

    private func deleteAll() async -> Bool {
        let providers = ProviderManager(
            automaticallyLoad: false,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: .inMemory()
        )
        let settings = SettingsViewModel(
            audioPlayer: .shared, providerManager: providers,
            settingsFilename: Constants.StorageKeys.settings, automaticallyLoad: false
        )
        return await DataDeletionService.deleteAllData(settingsViewModel: settings, providerManager: providers,
                                                      deleteKeychain: { true })
    }
}
