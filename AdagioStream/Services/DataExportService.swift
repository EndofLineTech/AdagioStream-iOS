import Foundation

public struct DataExportService {
    public struct ExportedData: Codable {
        public let exportDate: Date
        public let appVersion: String
        public let providers: [ExportedProvider]
        public let favorites: [String]
        public let savedSongs: [SavedSong]
        public let customPlaylists: [CustomPlaylist]
        public let favoriteGroups: [String]
        public let enabledGroups: [String]?
        public let settings: AppSettings
    }

    public struct ExportedProvider: Codable {
        public let name: String
        public let type: String
        public let isEnabled: Bool
        public let serverURL: String?
        public let username: String?
    }

    /// M3U URLs often embed credentials; the export has no importer, so redact them.
    static func exportableM3UURL(_ url: URL) -> String {
        DebugLogger.redactCredentials(url.absoluteString)
    }

    @MainActor
    public static func exportAll(providerManager: ProviderManager, persistence: PersistenceService) async -> ExportedData {
        let providers = providerManager.providers.map { provider -> ExportedProvider in
            switch provider.type {
            case .m3u(let url, _):
                return ExportedProvider(
                    name: provider.name,
                    type: "M3U",
                    isEnabled: provider.isEnabled,
                    serverURL: exportableM3UURL(url),
                    username: nil
                )
            case .xtreamCodes(let host, let username, _):
                return ExportedProvider(
                    name: provider.name,
                    type: "Xtream Codes",
                    isEnabled: provider.isEnabled,
                    serverURL: host.absoluteString,
                    username: username
                )
            case .subsonic(let host, let username, _):
                return ExportedProvider(
                    name: provider.name,
                    type: "Subsonic",
                    isEnabled: provider.isEnabled,
                    serverURL: host.absoluteString,
                    username: username
                )
            case .audiobookshelf(let host, let username, _):
                return ExportedProvider(
                    name: provider.name,
                    type: "Audiobookshelf",
                    isEnabled: provider.isEnabled,
                    serverURL: host.absoluteString,
                    username: username
                )
            }
        }

        let favorites: [String] = await persistence.loadOrDefault(
            from: Constants.StorageKeys.favorites, default: []
        )
        let savedSongs: [SavedSong] = await persistence.loadOrDefault(
            from: Constants.StorageKeys.savedSongs, default: []
        )
        let customPlaylists: [CustomPlaylist] = await persistence.loadOrDefault(
            from: Constants.StorageKeys.customPlaylists, default: []
        )
        let favoriteGroups: [String] = await persistence.loadOrDefault(
            from: Constants.StorageKeys.favoriteGroups, default: []
        )
        let enabledGroups: Set<String>? = try? await persistence.load(
            from: Constants.StorageKeys.enabledGroups
        )
        let settings: AppSettings = await persistence.loadOrDefault(
            from: Constants.StorageKeys.settings, default: .default
        )

        return ExportedData(
            exportDate: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            providers: providers,
            favorites: favorites,
            savedSongs: savedSongs,
            customPlaylists: customPlaylists,
            favoriteGroups: favoriteGroups,
            // Without ProviderManager's own entries, which are not group names.
            enabledGroups: enabledGroups.map { $0.filter { !$0.hasPrefix("\u{0}") } },
            settings: settings
        )
    }

    public static func writeExportFile(_ data: ExportedData) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let json = try encoder.encode(data)

        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("adagiostream-export.json")
        try json.write(to: fileURL)
        return fileURL
    }
}
