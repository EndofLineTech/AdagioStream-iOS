import Foundation

// Channel IDs across accounts (beads_mobilemusic-wejo). The ID a server or playlist sends is
// only unique inside its account. One M3U/Xtream account, the "first" one, keeps those IDs, so
// what was saved before still matches. Every other account's channels get
// "<account ID>:<sent ID>", as all accounts do on Android.

extension Channel {
    static func scopedID(_ id: String, in account: UUID) -> String { "\(account.uuidString):\(id)" }

    /// The ID as the server or playlist sent it.
    var sourceID: String {
        guard let providerID else { return id }
        let prefix = Self.scopedID("", in: providerID)
        return id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : id
    }

    /// `sourceID` of a saved ID, whose account may be gone.
    static func sourceID(ofSaved id: String) -> String {
        let account = id.prefix(36)
        let rest = id.dropFirst(36)
        return rest.first == ":" && UUID(uuidString: String(account)) != nil ? String(rest.dropFirst()) : id
    }
}

/// Stored on this device only: the accounts sync through iCloud, the favorites don't.
struct ChannelIDRecord: Codable, Equatable {
    /// Keeps its IDs. Stays set when the account is off, failing or deleted.
    private(set) var firstAccount: UUID?
    private var knownAccounts: Set<UUID> = []
    /// Saved IDs the first account had a channel for. They never match another account's
    /// channel, also when the first account is gone or drops the channel.
    var firstAccountIDs: Set<String> = []

    /// `accounts` are all M3U/Xtream accounts in the order of the list, loaded or not. Chooses
    /// again only when every account is new, as after deleting the only one and adding it again.
    mutating func chooseFirst(of accounts: [UUID]) {
        guard let candidate = accounts.first else { return }
        if firstAccount == nil || knownAccounts.isDisjoint(with: accounts) { firstAccount = candidate }
        knownAccounts.formUnion(accounts)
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
