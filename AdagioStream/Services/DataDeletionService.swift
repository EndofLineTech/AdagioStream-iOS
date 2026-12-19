import Foundation

extension Notification.Name {
    static let didDeleteAllData = Notification.Name("didDeleteAllData")
}

struct DataDeletionService {
    @MainActor
    static func deleteAllData(
        settingsViewModel: SettingsViewModel,
        providerManager: ProviderManager,
        sxmMetadataService: SXMMetadataService? = nil
    ) async {
        // 0. Playback, which would go on with an account that is gone, and write
        // what it plays to the widget and to the last-played item again
        AudioPlayerService.shared.stopFromUser()

        // 1. Keychain — provider credentials and Audiobookshelf tokens, also of accounts
        // deleted earlier or that can't be read
        KeychainService.deleteAll()

        // 2. App Support files — all JSON data
        let persistence = PersistenceService.shared
        for key in [
            Constants.StorageKeys.providers,
            Constants.StorageKeys.favorites,
            Constants.StorageKeys.settings,
            Constants.StorageKeys.enabledGroups,
            Constants.StorageKeys.favoriteGroups,
            Constants.StorageKeys.savedSongs,
            Constants.StorageKeys.customPlaylists
        ] {
            await persistence.delete(key)
        }

        // 2b. Music details stored for downloads (artists/albums/tracks)
        try? deleteMusicDetails(in: .shared)

        // 3. Image cache
        let appSupport = StorageLocation.applicationSupport
        let cacheDir = appSupport.appendingPathComponent("AdagioStream/image-cache", isDirectory: true)
        try? FileManager.default.removeItem(at: cacheDir)

        // 4. Debug logs
        DebugLogger.shared.clearLogs()

        // 5. UserDefaults — standard
        UserDefaults.standard.removeObject(forKey: "lastPlayedChannelID")
        LastPlayedItem.clear()

        // 6. UserDefaults — app group
        if let groupDefaults = UserDefaults(suiteName: Constants.AppGroup.identifier) {
            groupDefaults.removeObject(forKey: Constants.AppGroup.pendingSharedURLsKey)
        }

        // 6b. What the Now Playing widget shows, with its image
        #if os(iOS)
        NowPlayingWidgetWriter.shared.clear()
        #endif

        // 7. Time-shift temp files
        let tempDir = FileManager.default.temporaryDirectory
        if let tempFiles = try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil) {
            for file in tempFiles where file.pathExtension == "tmp" {
                try? FileManager.default.removeItem(at: file)
            }
        }

        // 8. Export file
        let exportFile = tempDir.appendingPathComponent("adagiostream-export.json")
        try? FileManager.default.removeItem(at: exportFile)

        resetRuntimeState(
            settingsViewModel: settingsViewModel,
            providerManager: providerManager,
            sxmMetadataService: sxmMetadataService ?? .shared
        )
    }

    static func deleteMusicDetails(in store: NavidromeStore) throws {
        try store.deleteMusicDetails()
    }

    @MainActor
    static func resetRuntimeState(
        settingsViewModel: SettingsViewModel,
        providerManager: ProviderManager,
        sxmMetadataService: SXMMetadataService
    ) {
        settingsViewModel.resetAfterDeletingAllData()
        providerManager.setSXMGroupSelection([])
        sxmMetadataService.stopPolling()
    }
}
