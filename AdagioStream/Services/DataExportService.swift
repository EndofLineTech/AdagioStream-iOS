import Foundation

public struct DataExportService {
    /// Android #162's export, key for key and in its order (beads_mobilemusic-5ho2, parity-59e, a41, omx): no login,
    /// password, token, user name or address, as nothing imports it and any host can hold a per-user token.
    public struct ExportedData {
        public let exportDate: Date
        public let appVersion: String
        public let appBuild: Int
        public let accounts: [Account]
        public let favorites: [Favorite]
        public let savedSongs: [Song]
        public let customPlaylists: [Playlist]
        public let favoriteGroups: [String]
        /// Nil: all, written as `"all"`.
        public let enabledGroups: [String]?
        public let settings: AppSettings
    }

    public struct Account {
        public let id: UUID
        public let name: String
        public let isEnabled: Bool
        public let type: String
    }

    public struct Favorite {
        public let channelName: String
        public let accountName: String?
    }

    /// Times in milliseconds since 1970, as Android's.
    public struct Song {
        public let artist: String
        public let title: String
        /// Not saved on iOS; null, as Android's for a song without one.
        public let album: String?
        public let channelName: String
        public let savedAt: Int64
    }

    public struct Playlist {
        public let id: UUID
        public let name: String
        public let createdAt: Int64
        public let updatedAt: Int64
        public let groups: [Group]
    }

    public struct Group {
        public let id: UUID
        public let name: String
        public let entries: [Entry]
    }

    /// Without stream and logo addresses (63ba).
    public struct Entry {
        public let id: UUID
        public let name: String
        public let sourceChannelID: String?
    }

    /// JSON in a set key order: JSONEncoder's keyed containers don't keep one.
    private indirect enum JSON {
        case text(String) // encoded already
        case array([JSON])
        case object([(String, JSON)])

        static func string(_ value: String?) -> JSON {
            // ponytail: try! as a String always encodes.
            .text(value.map { String(decoding: try! encoder.encode($0), as: UTF8.self) } ?? "null")
        }

        /// Slashes unescaped, as Android's.
        static var encoder: JSONEncoder {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return encoder
        }

        static func value(_ value: some CustomStringConvertible) -> JSON { .text(value.description) }

        func written(_ indent: String = "") -> String {
            let inner = indent + "  "
            switch self {
            case .text(let text): return text.replacingOccurrences(of: "\n", with: "\n" + indent)
            case .array(let items) where items.isEmpty: return "[]"
            case .object(let fields) where fields.isEmpty: return "{}"
            case .array(let items): return "[\n" + items.map { inner + $0.written(inner) }.joined(separator: ",\n") + "\n\(indent)]"
            case .object(let fields):
                return "{\n" + fields.map { inner + JSON.string($0.0).written() + " : " + $0.1.written(inner) }
                    .joined(separator: ",\n") + "\n\(indent)}"
            }
        }
    }

    /// The export file's text, in Android's key order.
    public static func json(_ data: ExportedData) throws -> String {
        // Sorted: the settings are each app's own, so in no shared order.
        let settings = String(decoding: try JSON.encoder.encode(data.settings), as: UTF8.self)
        func id(_ id: UUID) -> JSON { .string(id.uuidString) }
        func strings(_ names: [String]) -> JSON { .array(names.map { .string($0) }) }
        let accounts: [JSON] = data.accounts.map {
            .object([("id", id($0.id)), ("name", .string($0.name)), ("isEnabled", .value($0.isEnabled)), ("type", .string($0.type))])
        }
        let favorites: [JSON] = data.favorites.map { favorite in
            var fields: [(String, JSON)] = [("channelName", .string(favorite.channelName))]
            if let account = favorite.accountName { fields.append(("accountName", .string(account))) }
            return .object(fields)
        }
        let songs: [JSON] = data.savedSongs.map {
            .object([("artist", .string($0.artist)), ("title", .string($0.title)), ("album", .string($0.album)),
                     ("channelName", .string($0.channelName)), ("savedAt", .value($0.savedAt))])
        }
        func entry(_ entry: Entry) -> JSON {
            .object([("id", id(entry.id)), ("name", .string(entry.name)), ("sourceChannelID", .string(entry.sourceChannelID))])
        }
        func group(_ group: Group) -> JSON {
            .object([("id", id(group.id)), ("name", .string(group.name)), ("entries", .array(group.entries.map(entry)))])
        }
        let playlists: [JSON] = data.customPlaylists.map {
            .object([("id", id($0.id)), ("name", .string($0.name)), ("createdAt", .value($0.createdAt)),
                     ("updatedAt", .value($0.updatedAt)), ("groups", .array($0.groups.map(group)))])
        }
        let export = JSON.object([
            ("exportDate", .string(ISO8601DateFormatter().string(from: data.exportDate))),
            ("appVersion", .string(data.appVersion)),
            ("appBuild", .value(data.appBuild)),
            ("accounts", .array(accounts)),
            ("favorites", .array(favorites)),
            ("savedSongs", .array(songs)),
            ("customPlaylists", .array(playlists)),
            ("favoriteGroups", strings(data.favoriteGroups)),
            ("enabledGroups", data.enabledGroups.map(strings) ?? .string("all")),
            ("settings", .text(settings)),
        ])
        return export.written()
    }

    private static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    /// What the export calls a channel whose name is an address or host.
    static let sharedStream = "Shared Stream"

    /// A name shaped like a host, IPs included: `example.tv`, `10.0.0.5:8000` (63ba).
    private static let hostShape = try! NSRegularExpression(pattern: #"^[a-z0-9-]+(\.[a-z0-9-]+)+(:\d+)?$"#,
                                                            options: .caseInsensitive)

    private static func isHostShaped(_ name: String) -> Bool {
        hostShape.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    /// A channel's name for the export: before tkxx a shared stream could be named with its address, login included
    /// (879a), and a share's default name is its host, which can hold a per-user token. Any address or host shape
    /// (`://`, `@`, host) exports as "Shared Stream" (Android exportedChannelName). The saved name is not changed.
    /// ponytail: a login typed into a name with no address shape can't be told apart; needs the stream address saved with it.
    static func exportedChannelName(_ name: String) -> String {
        name.contains("://") || name.contains("@") || isHostShaped(name.trimmingCharacters(in: .whitespacesAndNewlines))
            ? sharedStream : name
    }

    /// An account's name for the export (parity-59e, Android exportedAccountName): its type's default when it is empty
    /// or holds, ignoring case, `://`, `@`, its user name or password, or a piece of its address (host, path or query
    /// piece of 3+ characters), or is shaped like a host.
    /// ponytail: a name that merely shares a 3+ letter word with the address gets the default too; safe side.
    static func exportedAccountName(_ provider: Provider) -> String {
        let (addresses, logins, fallback): ([URL], [String], String)
        switch provider.type {
        case .m3u(let url, let epg): (addresses, logins, fallback) = ([url] + [epg].compactMap { $0 }, [], "M3U")
        case .xtreamCodes(let host, let user, let password): (addresses, logins, fallback) = ([host], [user, password], "Xtream Codes")
        case .subsonic(let host, let user, let password): (addresses, logins, fallback) = ([host], [user, password], "Navidrome")
        // Its password too, unlike Android's, which keeps no password for it.
        case .audiobookshelf(let host, let user, let password): (addresses, logins, fallback) = ([host], [user, password], "Audiobookshelf")
        }
        let separators = CharacterSet(charactersIn: "/?&=#:@;")
        let tokens = addresses.flatMap { $0.absoluteString.components(separatedBy: separators) }.filter { $0.count >= 3 }
            + logins.filter { !$0.isEmpty }
        let pieces = ["://", "@"] + tokens + tokens.map(decoded)
        let name = provider.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let holdsLogin = pieces.contains { name.range(of: $0, options: .caseInsensitive) != nil } || isHostShaped(name)
        return name.isEmpty || holdsLogin ? fallback : name
    }

    /// Each run of valid escapes decoded, one that isn't (`%zz`, bad UTF-8) left as it is, so a bad escape elsewhere
    /// doesn't skip the check (Android CustomPlaylistManager.decoded).
    static func decoded(_ text: String) -> String {
        var text = text
        for match in escapeRun.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: text), let plain = text[range].removingPercentEncoding else { continue }
            text.replaceSubrange(range, with: plain)
        }
        return text
    }

    private static let escapeRun = try! NSRegularExpression(pattern: "(?:%[0-9A-Fa-f]{2})+")

    /// A group name for the export: By Provider groups are account names, By Source ones `account — group`
    /// (Channel.sourceGroupKey), each account name as [exportedAccountName]; else as a channel's name.
    static func exportedGroupName(_ name: String, _ providers: [Provider]) -> String {
        if let account = providers.first(where: { $0.name == name }) { return exportedAccountName(account) }
        // The longest, as one account's name can start another's.
        let source = providers.filter { name.hasPrefix($0.name + " — ") }.max { $0.name.count < $1.name.count }
        guard let source else {
            // Leftover of a deleted or renamed account: its old name can be a host, so scrub the part before " — " as a name.
            guard let split = name.range(of: " — ") else { return exportedChannelName(name) }
            return exportedChannelName(String(name[..<split.lowerBound])) + " — "
                + exportedChannelName(String(name[split.upperBound...]))
        }
        return exportedAccountName(source) + " — " + exportedChannelName(String(name.dropFirst(source.name.count + 3)))
    }

    private static func uniqued(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    /// A favourite's channel and account name, never its ID (parity-a41), in a hidden group too. One whose channel isn't loaded (an account
    /// that is off or failed, or before the first load) is named by its ID as the server sent it, as iOS saves no name with it, and by
    /// the account of its scope (parity-0l4).
    @MainActor
    private static func exportedFavorite(_ saved: String, _ manager: ProviderManager) -> Favorite {
        let channel = manager.loadedChannel(savedAs: saved)
        let account = channel.map { channel in manager.providers.first { $0.id == channel.providerID } } ?? manager.provider(ofSaved: saved)
        return Favorite(channelName: exportedChannelName(channel?.name ?? Channel.sourceID(ofSaved: saved)),
                        accountName: account.map(exportedAccountName))
    }

    /// Channel-ID spec, Q1 (beads_mobilemusic-gyx9): an M3U ID from before the login-free scheme, a UUID v3 of
    /// name and address that hashes the login, is left out. One still stored could not be moved and matches nothing.
    static func isOldM3UID(_ saved: String) -> Bool {
        Channel.sourceID(ofSaved: saved).range(of: oldM3UID, options: .regularExpression) != nil
    }

    private static let oldM3UID = #"^[0-9a-f]{8}-[0-9a-f]{4}-3[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}(#[0-9]+)?$"#

    /// Old IDs left out (gyx9), group names and the car station's account name as [exportedGroupName] (63ba).
    private static func exportable(_ settings: AppSettings, _ providers: [Provider]) -> AppSettings {
        var settings = settings
        if settings.startupStreamID.map(isOldM3UID) == true { settings.startupStreamID = nil }
        if settings.carPlayReconnectSpecificChannel.map({ isOldM3UID($0.channelID) }) == true {
            settings.carPlayReconnectSpecificChannel = nil
        }
        if let name = settings.carPlayReconnectSpecificChannel?.providerName {
            settings.carPlayReconnectSpecificChannel?.providerName = exportedGroupName(name, providers)
        }
        settings.selectedSXMGroupNames = Set(settings.selectedSXMGroupNames.map { exportedGroupName($0, providers) })
        return settings
    }

    /// Field by field, without stream and logo addresses (63ba): their hosts can hold a per-user token.
    private static func exportable(_ playlist: CustomPlaylist, _ providers: [Provider]) -> Playlist {
        Playlist(
            id: playlist.id, name: exportedChannelName(playlist.name),
            createdAt: milliseconds(playlist.createdAt), updatedAt: milliseconds(playlist.updatedAt),
            groups: playlist.groups.map { group in
                Group(id: group.id, name: exportedGroupName(group.name, providers), entries: group.entries.map {
                    Entry(id: $0.id, name: exportedChannelName($0.name), sourceChannelID: $0.sourceChannelID.flatMap {
                        isOldM3UID($0) ? nil : $0
                    })
                })
            })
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
        if let message = providerManager.accountsMessage {
            throw Unreadable(errorDescription: message)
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

        let providers = providerManager.providers
        func groups(_ names: [String]) -> [String] { uniqued(names.map { exportedGroupName($0, providers) }) }
        return ExportedData(
            exportDate: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            appBuild: (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap { Int($0) } ?? 0,
            accounts: providers.map { provider in
                let type = switch provider.type {
                case .m3u: "m3u"
                case .xtreamCodes: "xtream"
                case .subsonic: "subsonic"
                case .audiobookshelf: "audiobookshelf"
                }
                return Account(id: provider.id, name: exportedAccountName(provider), isEnabled: provider.isEnabled, type: type)
            },
            favorites: (favorites ?? []).filter { !isOldM3UID($0) }.map { exportedFavorite($0, providerManager) },
            savedSongs: (savedSongs ?? []).map {
                Song(artist: $0.artistDisplay, title: $0.title, album: nil, channelName: exportedChannelName($0.channelName),
                     savedAt: milliseconds($0.savedAt))
            },
            // Read before (or despite) the rename on load: an old name can still hold its login (j43s).
            customPlaylists: CustomPlaylistManager.withoutLoginNames(customPlaylists ?? []).map { exportable($0, providers) },
            favoriteGroups: groups(favoriteGroups ?? []),
            // Without ProviderManager's own entries, which are not group names.
            enabledGroups: enabledGroups.map { groups($0.filter { !$0.hasPrefix("\u{0}") }) },
            settings: exportable(settings ?? .default, providers)
        )
    }

    public static func writeExportFile(_ data: ExportedData) throws -> URL {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("adagiostream-export.json")
        try Data(json(data).utf8).write(to: fileURL)
        return fileURL
    }
}
