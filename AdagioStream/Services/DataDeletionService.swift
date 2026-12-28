import Foundation

extension Notification.Name {
    /// Also after a Delete All with a failed step, which leaves the user on the screen: `userInfo` then has
    /// `incompleteKey`. Either way what is in memory is dropped, so nothing deleted is saved again.
    static let didDeleteAllData = Notification.Name("didDeleteAllData")
}

struct DataDeletionService {
    static let incompleteKey = "incomplete"
    /// False when a step failed (parity-nhb, as Android): each step still runs, and running it all again is the retry.
    /// `deleteKeychain`: a test seam; a test host built without signing (CI) has no Keychain to delete from.
    @MainActor @discardableResult
    static func deleteAllData(
        settingsViewModel: SettingsViewModel,
        providerManager: ProviderManager,
        sxmMetadataService: SXMMetadataService? = nil,
        deleteKeychain: () -> Bool = { KeychainService.deleteAll() }
    ) async -> Bool {
        var failed = false
        // 0. Playback — an open offline audiobook would queue its place again
        AudioPlayerService.shared.stop()
        await AudioPlayerService.shared.progressEnqueue?.value

        // 0b. Queued book places, while the accounts are there (Android awjr). Not in offline mode.
        if !settingsViewModel.settings.offlineMode {
            await sendQueuedPlaces(via: providerManager.providers.filter(\.isEnabled).compactMap(ProviderManager.audiobookshelfAPI(for:)))
        }

        // Before the files: a load that is running must not write the channel ID record again.
        // Also forgets which account has the IDs without a scope.
        providerManager.resetAfterDeletingAllData()
        // A save the stopped load started (moving channel IDs) would bring its file back.
        await providerManager.waitForStoppedLoad()
        await settingsViewModel.waitUntilPersisted()

        // 0c. Downloads: music, books and episodes, in flight too, and what no row names (Android awjr, gmq0).
        if !(await DownloadManager.shared.deleteAll()) { failed = true }

        // 1. Keychain — provider credentials and Audiobookshelf tokens, also of accounts
        // deleted earlier or that can't be read
        AudiobookshelfAuth.deleteAllTokens { if !deleteKeychain() { failed = true } }

        // 2. App Support files — all JSON data
        let persistence = PersistenceService.shared
        for key in [
            Constants.StorageKeys.providers,
            Constants.StorageKeys.favorites,
            Constants.StorageKeys.channelIDs,
            Constants.StorageKeys.settings,
            Constants.StorageKeys.enabledGroups,
            Constants.StorageKeys.favoriteGroups,
            Constants.StorageKeys.savedSongs,
            Constants.StorageKeys.customPlaylists
        ] {
            await persistence.delete(key, keepingCopy: false)
            if await persistence.fileExists(key) { failed = true }
        }
        if !(await ABSProgressSyncQueue.shared.deleteAll()) { failed = true }
        if !(await persistence.deleteSetAsideFiles()) { failed = true }

        // 2b. Music details stored for downloads (artists/albums/tracks)
        do { try deleteMusicDetails(in: .shared) } catch { failed = true }

        // 3. Image cache
        let appSupport = StorageLocation.applicationSupport
        let cacheDir = appSupport.appendingPathComponent("AdagioStream/image-cache", isDirectory: true)
        if !remove(cacheDir) { failed = true }

        // 4. Debug logs
        DebugLogger.shared.clearLogs()

        // 5. UserDefaults — standard
        UserDefaults.standard.removeObject(forKey: "lastPlayedChannelID")
        LastPlayedItem.clear()

        // 6. UserDefaults — app group
        if let groupDefaults = UserDefaults(suiteName: Constants.AppGroup.identifier) {
            groupDefaults.removeObject(forKey: Constants.AppGroup.pendingSharedURLsKey)
        }

        // 7. Time-shift temp files
        let tempDir = FileManager.default.temporaryDirectory
        if let tempFiles = try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil) {
            for file in tempFiles where file.pathExtension == "tmp" {
                if !remove(file) { failed = true }
            }
        }

        // 8. Export file
        let exportFile = tempDir.appendingPathComponent("adagiostream-export.json")
        if !remove(exportFile) { failed = true }

        resetRuntimeState(
            settingsViewModel: settingsViewModel,
            providerManager: providerManager,
            sxmMetadataService: sxmMetadataService ?? .shared
        )
        return !failed
    }

    /// How long Delete All waits for the queued book places to be sent (Android's `SEND_BEFORE_DELETE_MS`).
    static let sendBeforeDeleteLimit: Duration = .seconds(5)

    /// One try to send the queued book places through `apis` before they are deleted (beads_mobilemusic-pzaz,
    /// Android awjr), waited for at most `limit`; failures are ignored. A send still on its way then goes on:
    /// the queue's `deleteAll` keeps it from putting anything back.
    static func sendQueuedPlaces(via apis: [AudiobookshelfAPI], queue: ABSProgressSyncQueue = .shared,
                                 limit: Duration = sendBeforeDeleteLimit) async {
        guard !apis.isEmpty, !(await queue.isEmpty) else { return }
        let (done, finish) = AsyncStream<Void>.makeStream()
        Task {
            await withTaskGroup(of: Void.self) { group in
                for api in apis { group.addTask { _ = await queue.flush(via: api) } }
            }
            finish.finish()
        }
        let timer = Task { try? await Task.sleep(for: limit); finish.finish() }
        for await _ in done {}
        timer.cancel()
    }

    static func deleteMusicDetails(in store: NavidromeStore) throws {
        try store.deleteMusicDetails()
    }

    /// True when nothing is left at `url`.
    private static func remove(_ url: URL) -> Bool {
        try? FileManager.default.removeItem(at: url)
        return !FileManager.default.fileExists(atPath: url.path)
    }

    @MainActor
    static func resetRuntimeState(
        settingsViewModel: SettingsViewModel,
        providerManager: ProviderManager,
        sxmMetadataService: SXMMetadataService
    ) {
        settingsViewModel.resetAfterDeletingAllData()
        providerManager.resetAfterDeletingAllData()
        providerManager.setSXMGroupSelection([])
        sxmMetadataService.stopPolling()
    }
}
