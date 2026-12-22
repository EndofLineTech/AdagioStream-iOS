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

    /// An export without the user's data would look complete, so there is none.
    private struct Unreadable: LocalizedError {
        let errorDescription: String?
    }

    private static func stored<T: Decodable & Sendable>(
        _ file: String, _ what: String, _ persistence: PersistenceService
    ) async throws -> T? {
        let value: T?
        do {
            value = try await persistence.stored(in: file)
        } catch {
            throw Unreadable(errorDescription: StoredDataProblem(error).message(for: what))
        }
        if await persistence.isDamaged(file) {
            throw Unreadable(errorDescription: StoredDataProblem.undecodable.message(for: what))
        }
        return value
    }

    /// Throws, with a message for the user, when something stored can't be read.
    @MainActor
    public static func exportAll(providerManager: ProviderManager, persistence: PersistenceService) async throws -> ExportedData {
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

        if let problem = providerManager.accountsProblem {
            throw Unreadable(errorDescription: problem.message(for: "saved accounts"))
        }
        if providerManager.hasUnknownAccounts {
            throw Unreadable(errorDescription: "Some of your saved accounts can't be read by this version of the app, "
                + "so nothing was exported. Update the app and try again.")
        }
        let favorites: [String]? = try await stored(Constants.StorageKeys.favorites, "favorites", persistence)
        let savedSongs: [SavedSong]? = try await stored(Constants.StorageKeys.savedSongs, "loved songs", persistence)
        let customPlaylists: [CustomPlaylist]? = try await stored(Constants.StorageKeys.customPlaylists, "playlists", persistence)
        let favoriteGroups: [String]? = try await stored(Constants.StorageKeys.favoriteGroups, "favorite groups", persistence)
        let enabledGroups: [String]? = try await stored(Constants.StorageKeys.enabledGroups, "hidden groups", persistence)
        let settings: AppSettings? = try await stored(Constants.StorageKeys.settings, "settings", persistence)

        return ExportedData(
            exportDate: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            providers: providers,
            favorites: favorites ?? [],
            savedSongs: savedSongs ?? [],
            customPlaylists: customPlaylists ?? [],
            favoriteGroups: favoriteGroups ?? [],
            // Without ProviderManager's own entries, which are not group names.
            enabledGroups: enabledGroups.map { $0.filter { !$0.hasPrefix("\u{0}") } },
            settings: settings ?? .default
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
