import Foundation

/// In-memory grouping of channels under a single category name. Identity
/// + equality + hash all key off `name`.
public struct ChannelGroup: Identifiable, Hashable {
    public var id: String { name }
    public let name: String
    public var channels: [Channel]
    public var isFavorite: Bool

    public init(name: String, channels: [Channel], isFavorite: Bool = false) {
        self.name = name
        self.channels = channels
        self.isFavorite = isFavorite
    }

    public var count: Int { channels.count }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(name)
    }

    public static func == (lhs: ChannelGroup, rhs: ChannelGroup) -> Bool {
        lhs.name == rhs.name
    }
}

/// A list row of a channel, for `ForEach`. One playlist entry can be in two playlists, so a list
/// can hold a channel ID twice (beads_mobilemusic-wu6z): `id` is the channel ID, with "#1", "#2"…
/// after its later copies, so each copy is a row of its own.
public struct ChannelRow: Identifiable {
    public let id: String
    public let channel: Channel
}

extension Array where Element == Channel {
    public var rows: [ChannelRow] {
        var seen: [String: Int] = [:]
        return map { channel in
            let copy = seen[channel.id, default: 0]
            seen[channel.id] = copy + 1
            return ChannelRow(id: copy == 0 ? channel.id : "\(channel.id)#\(copy)", channel: channel)
        }
    }
}

/// Why a channel screen has nothing to list. A load error comes before
/// `allGroupsHidden`: an account that failed may be the one whose groups were
/// shown, and the user needs its error and a Retry. `allGroupsHidden` goes next:
/// the groups filter empties `channels`, but `allGroupCounts` still has every
/// group, and a Retry (or "add an account") would not help there.
public enum ChannelListEmptyState: Equatable {
    case loadFailed, allGroupsHidden, noAccounts, noChannels

    /// `nil` when there are channels to show. Callers handle "still loading" before this.
    public static func resolve(
        channelCount: Int, groupCount: Int, providerCount: Int, loadFailed: Bool
    ) -> ChannelListEmptyState? {
        guard channelCount == 0 else { return nil }
        if loadFailed { return .loadFailed }
        if groupCount > 0 { return .allGroupsHidden }
        return providerCount == 0 ? .noAccounts : .noChannels
    }
}
