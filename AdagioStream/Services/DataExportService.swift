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

    /// Addresses often embed credentials, which the export promises to leave out. The host and the stream id stay, so
    /// that an import can find the server and the channel again. Like Android, where the login is a user and a password
    /// before a numeric stream id (`/live/<user>/<pass>/<id>`, `/<user>/<pass>/<id>`).
    static func exportableAddress(_ address: String) -> String {
        guard let parts = AddressParts(address) else { return "***" }
        var segments = parts.path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map { String($0) }
        let used = segments.indices.filter { !segments[$0].isEmpty }
        let kind = used.firstIndex { ["live", "movie", "series", "timeshift"].contains(segments[$0].lowercased()) }
        let first = kind.map { $0 + 1 } ?? 0
        let endsInStreamID = used.last.map {
            segments[$0].range(of: "^[0-9]+(?![A-Za-z0-9])", options: .regularExpression) != nil
        } ?? false
        // A password with an unencoded ? or # runs on into these.
        let goesOn = parts.fragment.contains("/") || parts.query.prefix { $0 != "=" }.contains("/")
        var hidden: ArraySlice<Int> = []
        if goesOn {
            hidden = used[...]
        } else if endsInStreamID, used.count - first >= 3 {
            hidden = used[first...].dropLast()
        } else if kind != nil, used.count - first >= 2 {
            hidden = used[first...].prefix(2)
        }
        // Another address, or a login, inside this one.
        hidden += used.filter { holdsAddress(segments[$0]) }
        for i in hidden { segments[i] = "***" }

        var query = DebugLogger.hideParameters(parts.query)
        if goesOn, !query.isEmpty { query = "?***" }
        query = query.split(separator: "&", omittingEmptySubsequences: false).map { item in
            guard holdsAddress(String(item)) else { return String(item) }
            return item.split(separator: "=", maxSplits: 1)[0] + "=***"
        }.joined(separator: "&")
        return "\(parts.scheme)://\(parts.login.isEmpty ? "" : "***@")\(parts.host)\(segments.joined(separator: "/"))"
            + query + (parts.fragment.isEmpty ? "" : "#***")
    }

    private static func holdsAddress(_ text: String) -> Bool {
        var plain = text
        for _ in 0..<3 { plain = plain.removingPercentEncoding ?? plain }
        return plain.contains("://") || (plain.contains(":") && plain.contains("@"))
    }

    private static func exportableURL(_ url: URL) -> URL {
        URL(string: exportableAddress(url.absoluteString)) ?? URL(fileURLWithPath: "/")
    }

    private static func exportable(_ playlist: CustomPlaylist) -> CustomPlaylist {
        var playlist = playlist
        playlist.groups = playlist.groups.map { group in
            var group = group
            group.entries = group.entries.map { entry in
                var entry = entry
                entry.streamURL = exportableURL(entry.streamURL)
                entry.logoURL = entry.logoURL.map(exportableURL)
                return entry
            }
            return group
        }
        return playlist
    }

    private static func exportable(_ song: SavedSong) -> SavedSong {
        SavedSong(
            id: song.id, trackID: song.trackID, title: song.title, artists: song.artists,
            artworkURLString: song.artworkURLString.map(exportableAddress), channelName: song.channelName,
            channelLogoURLString: song.channelLogoURLString.map(exportableAddress), savedAt: song.savedAt)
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
                    serverURL: exportableAddress(url.absoluteString),
                    username: nil
                )
            case .xtreamCodes(let host, let username, _):
                return ExportedProvider(
                    name: provider.name,
                    type: "Xtream Codes",
                    isEnabled: provider.isEnabled,
                    serverURL: exportableAddress(host.absoluteString),
                    username: username
                )
            case .subsonic(let host, let username, _):
                return ExportedProvider(
                    name: provider.name,
                    type: "Subsonic",
                    isEnabled: provider.isEnabled,
                    serverURL: exportableAddress(host.absoluteString),
                    username: username
                )
            case .audiobookshelf(let host, let username, _):
                return ExportedProvider(
                    name: provider.name,
                    type: "Audiobookshelf",
                    isEnabled: provider.isEnabled,
                    serverURL: exportableAddress(host.absoluteString),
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
            savedSongs: (savedSongs ?? []).map(exportable),
            customPlaylists: (customPlaylists ?? []).map(exportable),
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
