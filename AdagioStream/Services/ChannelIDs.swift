import CryptoKit
import Foundation

// Channel IDs across accounts (beads_mobilemusic-wejo). The ID a server or playlist sends is
// only unique inside its account. The rules:
// - Each login (type, server and user name, not the password) has one scope. Accounts with the
//   same login share it; different logins never do. A deleted login keeps its scope, so it
//   gets its channels back when it is added again.
// - An account whose server or user name is edited keeps its scope, as on Android, unless
//   another account still has the old login or the new login has a scope already.
// - The first account's login when the record is made keeps the sent IDs without a scope, so
//   what was saved before still matches. No other login ever gets them.
// - Saved IDs are not rewritten for scopes; only M3U IDs without a tvg-id move to the login-free scheme
//   (docs/design/channel-id-scheme.md, section 3). An ID saved by an older version (`olderIDs`) shows the
//   unprefixed login's channel, or else that of the first account that was there when the
//   record was made (`olderScopes`) and has it, as the old version showed it.
// - The record is kept on this device only, out of backups. Without it (a restore, a new phone)
//   or when it is damaged (a copy is kept), a new one is made in which only the account noted in
//   `ownerKey` keeps the IDs without a scope: the same account, so edited ones too (rule two).
//   An account ID is made once, with UUID(), and an edit keeps it with the account's type, so
//   it never stands for an unrelated provider. Other accounts' saved channels hide, none moves.

extension Channel {
    /// `scope` is nil for the unprefixed login.
    static func scopedID(_ id: String, in scope: UUID?) -> String { scope.map { "\($0.uuidString):\(id)" } ?? id }

    /// The ID as the server or playlist sent it.
    var sourceID: String { Self.sourceID(ofSaved: id) }

    static func sourceID(ofSaved id: String) -> String { scope(ofSaved: id) == nil ? id : String(id.dropFirst(37)) }

    static func scope(ofSaved id: String) -> UUID? {
        id.dropFirst(36).first == ":" ? UUID(uuidString: String(id.prefix(36))) : nil
    }
}

private extension Provider.ProviderType {
    /// What tells this account from others. Without the password, which can change.
    var identity: [String] {
        switch self {
        case .m3u(let url, _): return ["m3u", Self.withoutPassword(url)]
        case .xtreamCodes(let host, let username, _): return ["xtream", Self.withoutPassword(host), username]
        case .subsonic, .audiobookshelf: return []
        }
    }

    static func withoutPassword(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        parts.password = nil
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        if let items = parts.queryItems, items.contains(where: { $0.name.lowercased() == "username" }) {
            parts.queryItems = items.filter { $0.name.lowercased() != "password" }
        }
        return parts.string ?? url.absoluteString
    }
}

/// Stored on this device only, excluded from backups. See the rules above.
struct ChannelIDRecord: Codable, Equatable {
    /// Test seam, as `LastPlayedItem.defaults`.
    static var defaults: UserDefaults = .standard
    /// The ID of the account with the unprefixed IDs, "" when none is there, missing before the
    /// first record. Backed up, unlike the record: it is all a restore can go by.
    static let ownerKey = "channelIDsUnprefixedAccount"

    private struct Login: Codable, Equatable {
        /// Nil: the sent IDs are used as they are.
        let scope: UUID?
    }

    private var salt = UUID().uuidString
    /// Salted hash of a login → its scope. Deleted logins stay, so they get theirs back.
    private var logins: [String: Login] = [:]
    /// Account → its login at the last load, to tell an edit from a new account.
    private var accounts: [UUID: String] = [:]
    /// Only until a login gets the unprefixed IDs.
    private var unprefixedIsFree = true
    /// Saved by a version before scopes; read as described above.
    private(set) var olderIDs: Set<String> = []
    /// Scopes of the accounts there when the record was made: only they may show `olderIDs`.
    private var olderScopes: Set<UUID> = []

    init() {}

    /// For the record made at the first launch of this version: `ids` are all saved then.
    mutating func noteOlderIDs(_ ids: Set<String>, accounts providers: [Provider]) {
        olderIDs = ids.filter { Channel.scope(ofSaved: $0) == nil }
        // Saved channels of an account deleted before the update aren't given to a new one.
        unprefixedIsFree = unprefixedIsFree && (providers.contains { $0.type.hasChannels } || olderIDs.isEmpty)
        update(with: providers)
        olderScopes = Set(providers.compactMap { logins[hash($0.type.identity)]?.scope })
    }

    /// Instead of a record that is lost or damaged: only `owner` keeps the unprefixed IDs.
    init(replacingFor owner: Provider?) {
        unprefixedIsFree = false
        guard let owner, owner.type.hasChannels else { return }
        logins[hash(owner.type.identity)] = Login(scope: nil)
        accounts[owner.id] = hash(owner.type.identity)
    }

    /// Call before loading. `providers` are all accounts in the order of the list, loaded or not.
    mutating func update(with providers: [Provider]) {
        let current = providers.filter(\.type.hasChannels).map { ($0.id, hash($0.type.identity)) }
        for (id, login) in current {
            defer { accounts[id] = login }
            if let old = accounts[id], old != login, logins[login] == nil, let scope = logins[old],
               !current.contains(where: { $0.0 != id && $0.1 == old }) {
                logins[login] = scope // edited: the account keeps its saved channels
                logins[old] = nil
            } else if logins[login] == nil {
                logins[login] = Login(scope: unprefixedIsFree ? nil : UUID())
                unprefixedIsFree = false
            }
        }
    }

    /// What goes before the sent IDs of `provider`'s channels; nil for a login not recorded yet.
    func idPrefix(of provider: Provider) -> String? {
        guard provider.type.hasChannels else { return "" } // no channels to tell apart
        return logins[hash(provider.type.identity)].map { Channel.scopedID("", in: $0.scope) }
    }

    /// The first of `providers` with the unprefixed IDs, for `ownerKey`.
    func owner(in providers: [Provider]) -> Provider? { providers.first { $0.type.hasChannels && idPrefix(of: $0) == "" } }

    /// Whether the channel `id` may show an ID saved by an older version.
    func mayShowOlderID(_ id: String) -> Bool { Channel.scope(ofSaved: id).map(olderScopes.contains) ?? true }

    /// The user picked `id` in this version, so it is its login's for good.
    mutating func picked(_ id: String) { olderIDs.remove(id) }

    /// Older IDs moved to the login-free M3U scheme stay older ones (beads_mobilemusic-gyx9).
    mutating func moveOlderIDs(_ moved: [String: String]) { olderIDs = Set(olderIDs.map { moved[$0] ?? $0 }) }

    private func hash(_ parts: [String]) -> String {
        SHA256.hash(data: Data(([salt] + parts).joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// The channels of all accounts, without exact copies, and what is needed to find the channel
/// for a saved ID. Built off the main thread.
struct ChannelIndex {
    private(set) var channels: [Channel] = []
    /// Every ID, also of copies that were left out.
    private var ids: Set<String> = []
    /// A copy that was left out → the same channel in the list.
    private var shownInstead: [String: String] = [:]
    /// Sent ID → IDs in the other accounts, in the order of the list.
    private var scopedIDs: [String: [String]] = [:]

    private struct Copy: Hashable {
        let sourceID: String
        let streamURL: URL
        let group: String
    }

    init() {}

    /// Leaves a channel out when an earlier one has the same ID, address and group, which
    /// happens when an account is added twice. Playlists list one station in several groups.
    init(_ all: [Channel]) {
        var seen: [Copy: String] = [:]
        for channel in all where ids.insert(channel.id).inserted {
            let sourceID = channel.sourceID
            if sourceID != channel.id { scopedIDs[sourceID, default: []].append(channel.id) }
            let copy = Copy(sourceID: sourceID, streamURL: channel.streamURL, group: channel.group)
            if let shown = seen[copy] {
                shownInstead[channel.id] = shown
            } else {
                seen[copy] = channel.id
                channels.append(channel)
            }
        }
    }

    func contains(_ id: String) -> Bool { ids.contains(id) }
    func shownID(_ id: String) -> String { shownInstead[id] ?? id }
    func otherAccountsIDs(for id: String) -> [String] { scopedIDs[id] ?? [] }
}
