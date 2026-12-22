import CryptoKit
import Foundation

// Channel IDs across accounts (beads_mobilemusic-wejo). The ID a server or playlist sends is
// only unique inside its account. One M3U/Xtream account, the "first" one, keeps those IDs, so
// what was saved before still matches. Every other account's channels get "<scope>:<sent ID>".
// The scope is the account's ID, or that of the same account added before. It is remembered in
// `ChannelIDRecord`, so saved IDs match again when an account is deleted and added again, or
// when one of two identical accounts is deleted.

extension Channel {
    /// `scope` is nil for the first account.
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

/// Stored on this device only: the accounts sync through iCloud, the favorites don't.
struct ChannelIDRecord: Codable, Equatable {
    private struct Account: Codable, Equatable {
        let id: UUID
        /// Salted hashes, so the file holds no login or address.
        var identity: String
        var name: String
        /// Nil for the first account. Accounts with the same scope have the same identity.
        var scope: UUID?
    }

    private var salt = UUID().uuidString
    /// Every M3U/Xtream account there was, also deleted ones.
    private var accounts: [Account] = []
    /// Saved IDs that are known to be the first account's. They never match another account's
    /// channel, also when the first account is gone or drops the channel.
    private(set) var firstAccountIDs: Set<String> = []

    /// Call before loading. `providers` are all accounts in the order of the list, loaded or not.
    mutating func update(with providers: [Provider]) {
        let current = providers.filter(\.type.hasChannels).map {
            Account(id: $0.id, identity: hash($0.type.identity), name: hash([$0.name]), scope: nil)
        }
        let isPresent: (Account) -> Bool = { account in current.contains { $0.id == account.id } }

        for account in current {
            guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { continue }
            accounts[index].name = account.name
            guard accounts[index].identity != account.identity else { continue }
            // Another address or user: it keeps its scope, unless an identical account needs that.
            let scope = accounts[index].scope
            accounts[index].identity = account.identity
            if accounts.contains(where: { $0.id != account.id && $0.scope == scope && isPresent($0) }) {
                accounts[index].scope = UUID()
            } else {
                accounts.removeAll { $0.id != account.id && $0.scope == scope }
            }
        }

        let new = current.filter { account in !accounts.contains { $0.id == account.id } }
        // No account was here before: the saved IDs are the new first one's, as with one account.
        if new.count == current.count, !new.contains(where: { account in accounts.contains { $0.identity == account.identity } }) {
            accounts.removeAll { $0.scope == nil }
        }
        for var account in new {
            let same = accounts.filter { $0.identity == account.identity }
            if let known = same.first(where: { !isPresent($0) }) ?? same.first {
                account.scope = known.scope
            } else if accounts.contains(where: { $0.scope == nil }) {
                account.scope = accounts.contains { $0.scope == account.id } ? UUID() : account.id
            }
            accounts.append(account)
        }
    }

    /// `ids` are the first account's, except those with an account in them.
    mutating func remember(_ ids: [String]) {
        firstAccountIDs.formUnion(ids.filter { Channel.scope(ofSaved: $0) == nil })
    }

    /// Saved without an account, by a version that didn't know whose it is.
    func isUnassigned(_ id: String) -> Bool { !firstAccountIDs.contains(id) && Channel.scope(ofSaved: id) == nil }

    func scope(of account: UUID) -> UUID? { accounts.first { $0.id == account }?.scope }

    /// The scopes of the accounts that are, or were when deleted, called `name`.
    func scopes(named name: String?) -> Set<UUID?> {
        guard let name = name.map({ hash([$0]) }) else { return [] }
        return Set(accounts.filter { $0.name == name }.map(\.scope))
    }

    /// `id` in accounts that were changed into the one it belongs to.
    func copies(of id: String) -> [String] {
        let scope = Channel.scope(ofSaved: id)
        guard let identity = accounts.first(where: { $0.scope == scope })?.identity else { return [] }
        return accounts.filter { $0.identity == identity && $0.scope != scope }
            .map { Channel.scopedID(Channel.sourceID(ofSaved: id), in: $0.scope) }
    }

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
