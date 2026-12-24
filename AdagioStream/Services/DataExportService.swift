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

    /// Addresses often embed logins: in the user info, in any path segment, in the query and after a `#`. The export
    /// keeps only the scheme, host and port, and the last path segment when it's a stream number (`12`, `12.ts`), which
    /// an import needs to find the server and the stream again. All else is `***`.
    /// ponytail: a plain address loses its folders too; a future import that needs them must ask again.
    static func exportableAddress(_ address: String) -> String {
        guard let parts = AddressParts(address) else { return "***" }
        // An unencoded / ? or # in a password makes its first part look like the host.
        guard !(parts.path + parts.query + parts.fragment).unicodeScalars.contains("@") else { return "\(parts.scheme)://***" }
        let last = parts.path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).last.map { String($0) } ?? ""
        let keepsLast = last.range(of: streamNumber, options: [.regularExpression, .caseInsensitive]) != nil
        let rest = keepsLast ? String(parts.path.unicodeScalars.dropLast(last.unicodeScalars.count + 1)) : parts.path
        return "\(parts.scheme)://\(parts.login.isEmpty ? "" : "***@")\(parts.host)"
            + (rest.contains { $0 != "/" } ? "/***" : "") + (keepsLast ? "/" + last : "")
            + (parts.query.isEmpty ? "" : "?***") + (parts.fragment.isEmpty ? "" : "#***")
    }

    /// A number, with or without a common file extension.
    private static let streamNumber = #"^[0-9]+(?:\.(?:"# + DebugLogger.knownExtensions + "))?$"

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
            artworkURLString: song.artworkURLString.map(exportableAddress), channelName: exportableChannelName(song.channelName),
            channelLogoURLString: song.channelLogoURLString.map(exportableAddress), savedAt: song.savedAt)
    }

    /// A loved song keeps the name its channel had, and before lv2d a shared stream was named with its address,
    /// login included (879a). The song has no stream address to check against, so any address shape (`://`, `@`)
    /// gets the name a share gets now.
    /// ponytail: a login typed into a name with no address shape can't be told apart here; needs the stream URL on SavedSong.
    static func exportableChannelName(_ name: String) -> String {
        guard !name.isEmpty, ShareURLValidation.usableName(name, url: nil) == nil else { return name }
        return URL(string: name).map { ProviderFormValidation.sharedEntryName(typed: nil, url: $0) } ?? "Shared Stream"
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
            // Read before (or despite) the rename on load: an old name can still hold its login (j43s).
            customPlaylists: CustomPlaylistManager.withoutLoginNames(customPlaylists ?? []).map(exportable),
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
