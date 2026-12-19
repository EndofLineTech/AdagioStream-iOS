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
