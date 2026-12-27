import CryptoKit
import Foundation

// Channel IDs across accounts (beads_mobilemusic-wejo). The ID a server or playlist sends is
// only unique inside its account. The rules:
// - Each account has its own scope, as on Android (beads_mobilemusic-00um): two accounts never
//   share one, also with the same login (type, server and user name, not the password).
// - A deleted account's scope stays with its login. An account added with that login takes the
//   earliest such free scope, so it gets its channels back. An account never gives up its scope.
// - An account whose server or user name is edited keeps its scope, as on Android.
// - Before beads_mobilemusic-00um accounts with one login shared its scope. At the update the
//   first of them in the list keeps it, with what was saved in it; the others get new ones.
// - The first account when the record is made keeps the sent IDs without a scope, so what was
//   saved before still matches. No account with another login ever gets them.
// - Saved IDs are not rewritten for scopes; only M3U IDs without a tvg-id move to the login-free scheme
//   (docs/design/channel-id-scheme.md, section 3). An ID saved by an older version (`olderIDs`) shows the
//   unprefixed account's channel, or else that of the first account that was there when the
//   record was made (`olderScopes`) and has it, as the old version showed it.
// - The record is kept on this device only, out of backups. Without it (a restore, a new phone)
//   or when it is damaged (a copy is kept), a new one is made in which only the account noted in
//   `ownerKey` keeps the IDs without a scope: the same account, so edited ones too (rule three).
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

    private struct Scope: Codable, Equatable {
        /// Salted hash of the login it was last used with.
        var login: String
        /// Nil: the sent IDs are used as they are.
        let scope: UUID?
        /// Free when this account is gone.
        var account: UUID?
    }

    private var salt = UUID().uuidString
    /// Every scope, in the order made. Nil in a record stored before beads_mobilemusic-00um.
    private var scopes: [Scope]? = []
    /// Before beads_mobilemusic-00um: salted hash of a login → the scope its accounts shared.
    private var logins: [String: Login] = [:]
    /// Before beads_mobilemusic-00um: account → its login at the last load.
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
        olderScopes = Set(providers.compactMap { scope(of: $0)?.scope })
    }

    /// Instead of a record that is lost or damaged: only `owner` keeps the unprefixed IDs.
    init(replacingFor owner: Provider?) {
        unprefixedIsFree = false
        guard let owner, owner.type.hasChannels else { return }
        scopes = [Scope(login: hash(owner.type.identity), scope: nil, account: owner.id)]
    }

    /// Call before loading. `providers` are all accounts in the order of the list, loaded or not.
    mutating func update(with providers: [Provider]) {
        let current = providers.filter(\.type.hasChannels).map { ($0.id, hash($0.type.identity)) }
        var scopes = self.scopes ?? scopesOfOlderRecord(current)
        let ids = Set(current.map(\.0))
        for (id, login) in current {
            if let mine = scopes.firstIndex(where: { $0.account == id }) {
                scopes[mine].login = login // edited or not, the account keeps its scope
            } else if let free = scopes.firstIndex(where: { $0.login == login && $0.account.map(ids.contains) != true }) {
                scopes[free].account = id // added again: gets the deleted one's saved channels
            } else {
                scopes.append(Scope(login: login, scope: unprefixedIsFree ? nil : UUID(), account: id))
                unprefixedIsFree = false
            }
        }
        self.scopes = scopes
    }

    /// The scopes of a record stored before beads_mobilemusic-00um, read as that version read
    /// them. Of the accounts that shared a scope the first in the list keeps it; `update` gives
    /// the others new ones. A deleted login's scope stays free for it.
    private mutating func scopesOfOlderRecord(_ current: [(UUID, String)]) -> [Scope] {
        var scopes: [Scope] = []
        for (id, login) in current {
            var shared = logins[login]
            // That version's edit rule: the account kept its scope unless another one had the old login.
            if shared == nil, let old = accounts[id], !current.contains(where: { $0.0 != id && $0.1 == old }) {
                shared = logins.removeValue(forKey: old)
            }
            if let shared, !scopes.contains(where: { $0.scope == shared.scope }) {
                scopes.append(Scope(login: login, scope: shared.scope, account: id))
            }
        }
        for (login, deleted) in logins.sorted(by: { $0.key < $1.key }) where !scopes.contains(where: { $0.scope == deleted.scope }) {
            scopes.append(Scope(login: login, scope: deleted.scope))
        }
        logins = [:]
        accounts = [:]
        return scopes
    }

    /// What goes before the sent IDs of `provider`'s channels; nil for a login not recorded yet.
    func idPrefix(of provider: Provider) -> String? {
        guard provider.type.hasChannels else { return "" } // no channels to tell apart
        return scope(of: provider).map { Channel.scopedID("", in: $0.scope) }
    }

    private func scope(of provider: Provider) -> Scope? { scopes?.first { $0.account == provider.id } }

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

/// The channels of all accounts and what is needed to find the channel for a saved ID. Each
/// account's are listed, also two with one login (beads_mobilemusic-00um). Built off the main thread.
struct ChannelIndex {
    private(set) var channels: [Channel] = []
    private var ids: Set<String> = []
    /// Sent ID → IDs in the other accounts, in the order of the list.
    private var scopedIDs: [String: [String]] = [:]

    init() {}

    /// Leaves out a channel whose ID an earlier one has.
    init(_ all: [Channel]) {
        for channel in all where ids.insert(channel.id).inserted {
            let sourceID = channel.sourceID
            if sourceID != channel.id { scopedIDs[sourceID, default: []].append(channel.id) }
            channels.append(channel)
        }
    }

    func contains(_ id: String) -> Bool { ids.contains(id) }
    func otherAccountsIDs(for id: String) -> [String] { scopedIDs[id] ?? [] }
}
