import CryptoKit
import Foundation

// Channel IDs across accounts (beads_mobilemusic-wejo). The ID a server or playlist sends is
// only unique inside its account. The rules:
// - Each login (type, server and user name, not the password) gets one scope, for good.
//   Accounts with the same login share it; different logins never do.
// - One login keeps the sent IDs without a scope, so what was saved before still matches: the
//   first account's when the record is made. No other login ever gets them.
// - Saved IDs are never rewritten. An ID saved by an older version (`olderIDs`) shows the
//   unprefixed login's channel, or else the first other account's that has it, as that
//   version showed it.
// - The record is kept on this device only, out of backups. Without it, or when it is damaged
//   (a copy is kept), a new one is made in which only the account remembered in `ownerKey`
//   keeps the unprefixed IDs: saved channels may hide, but never show another login's.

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
    /// The ID of the account whose login has the unprefixed IDs, "" when none is there, missing
    /// before the first record. Backed up, unlike the record: it is all a restore can go by.
    static let ownerKey = "channelIDsUnprefixedAccount"

    private struct Login: Codable, Equatable {
        /// Nil: the sent IDs are used as they are.
        let scope: UUID?
    }

    private var salt = UUID().uuidString
    /// Salted hash of a login → its scope. Deleted logins stay, so they get theirs back.
    private var logins: [String: Login] = [:]
    /// Only until a login gets the unprefixed IDs.
    private var unprefixedIsFree = true
    /// Saved by a version before scopes; read as described above.
    private(set) var olderIDs: Set<String> = []

    init() {}

    /// For the record made at the first launch of this version: `ids` are all saved then.
    mutating func noteOlderIDs(_ ids: Set<String>, hasAccounts: Bool) {
        olderIDs = ids.filter { Channel.scope(ofSaved: $0) == nil }
        // Saved channels of an account deleted before the update aren't given to a new one.
        unprefixedIsFree = unprefixedIsFree && (hasAccounts || olderIDs.isEmpty)
    }

    /// Instead of a record that is lost or damaged: only `owner`'s login keeps the unprefixed IDs.
    init(replacingFor owner: Provider?) {
        unprefixedIsFree = false
        if let owner, owner.type.hasChannels { logins[hash(owner.type.identity)] = Login(scope: nil) }
    }

    /// Call before loading. `providers` are all accounts in the order of the list, loaded or not.
    mutating func update(with providers: [Provider]) {
        for provider in providers where provider.type.hasChannels {
            let identity = hash(provider.type.identity)
            guard logins[identity] == nil else { continue }
            logins[identity] = Login(scope: unprefixedIsFree ? nil : UUID())
            unprefixedIsFree = false
        }
    }

    /// What goes before the sent IDs of `provider`'s channels; nil for a login not recorded yet.
    func idPrefix(of provider: Provider) -> String? {
        guard provider.type.hasChannels else { return "" } // no channels to tell apart
        return logins[hash(provider.type.identity)].map { Channel.scopedID("", in: $0.scope) }
    }

    /// The first of `providers` with the unprefixed IDs, for `ownerKey`.
    func owner(in providers: [Provider]) -> Provider? { providers.first { $0.type.hasChannels && idPrefix(of: $0) == "" } }

    /// The user picked `id` in this version, so it is its login's for good.
    mutating func picked(_ id: String) { olderIDs.remove(id) }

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
