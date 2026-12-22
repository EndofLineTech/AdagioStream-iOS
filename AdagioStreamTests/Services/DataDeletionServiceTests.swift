import XCTest
@testable import AdagioStream

/// beads_mobilemusic-zzfn: Delete All My Data leaves nothing behind.
@MainActor
final class DataDeletionServiceTests: XCTestCase {
    private let persistence = PersistenceService.shared
    private let player = AudioPlayerService.shared

    override func tearDown() async throws {
        player.stop()
        await ABSProgressSyncQueue.shared.deleteAll()
        await persistence.delete(Constants.StorageKeys.favorites)
        await persistence.deleteSetAsideFiles()
    }

    /// A file without read permission stands in for a full disk: no copy can be made of it.
    func testADamagedFileIsRemovedWhenItCannotBeCopied() async throws {
        let file = Constants.StorageKeys.favorites
        let url = await persistence.baseDirectoryURL().appendingPathComponent(file)
        try Data("not json".utf8).write(to: url)
        let read: [String]? = try await persistence.stored(in: file)
        XCTAssertNil(read)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        await deleteAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAnOpenAudiobookDoesNotRefillTheProgressQueue() async throws {
        let host = URL(string: "https://abs.example")!
        let auth = AudiobookshelfAuth(
            host: host, username: "u", password: "p", providerID: "delete-all",
            loadTokens: { _ in nil }, saveTokens: { _, _ in }, clearTokens: { _ in }
        )
        let file = AudiobookTimeline.File(index: 0, startOffset: 0, duration: 100, contentPath: "/b")
        player.audiobookSession = AudiobookSession(
            book: Audiobook(id: "b", libraryItemId: "b", libraryId: "l", title: "Book", updatedAt: 0), sessionID: "s",
            timeline: AudiobookTimeline(files: [file]), api: AudiobookshelfAPI(host: host, auth: auth),
            startFile: file, startGlobalTime: 0, isOffline: true
        )
        player.syncAudiobookProgress(force: true)
        await deleteAll()
        XCTAssertNil(player.audiobookSession)
        let isEmpty = await ABSProgressSyncQueue.shared.isEmpty
        XCTAssertTrue(isEmpty)
    }

    private func deleteAll() async {
        let providers = ProviderManager(
            automaticallyLoad: false,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: .inMemory()
        )
        let settings = SettingsViewModel(
            audioPlayer: player, providerManager: providers,
            settingsFilename: Constants.StorageKeys.settings, automaticallyLoad: false
        )
        await DataDeletionService.deleteAllData(settingsViewModel: settings, providerManager: providers)
    }
}
