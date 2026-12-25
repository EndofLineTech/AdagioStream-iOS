import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// A single channel (radio or TV stream) belonging to a `Provider` or
/// `CustomPlaylist`.
public struct Channel: Codable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let streamURL: URL
    public let logoURL: URL?
    public let group: String
    public let epgChannelID: String?
    public var isFavorite: Bool
    public var providerName: String?
    public var isCustomPlaylist: Bool
    /// Owning `Provider.id`; nil for custom-playlist channels and old stored data.
    /// Scopes EPG lookups (beads_mobilemusic-88vt).
    public var providerID: UUID?
    /// The ID an M3U channel without a tvg-id had before the login-free scheme, as sent, for
    /// moving saved IDs (docs/design/channel-id-scheme.md). Only on what the parser returns; never
    /// stored, so it is not in `CodingKeys`.
    var legacyID: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, streamURL, logoURL, group, epgChannelID, isFavorite, providerName, isCustomPlaylist, providerID
    }

    /// Memberwise initializer. All defaults match pre-extraction iOS values
    /// to preserve existing Codable shape.
    public init(
        id: String,
        name: String,
        streamURL: URL,
        logoURL: URL? = nil,
        group: String = "Uncategorized",
        epgChannelID: String? = nil,
        isFavorite: Bool = false,
        providerName: String? = nil,
        isCustomPlaylist: Bool = false,
        providerID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.streamURL = streamURL
        self.logoURL = logoURL
        self.group = group
        self.epgChannelID = epgChannelID
        self.isFavorite = isFavorite
        self.providerName = providerName
        self.isCustomPlaylist = isCustomPlaylist
        self.providerID = providerID
    }

    /// Tolerant decoder — every recently-added field is `decodeIfPresent`
    /// so older on-disk data still loads.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        streamURL = try container.decode(URL.self, forKey: .streamURL)
        logoURL = try container.decodeIfPresent(URL.self, forKey: .logoURL)
        group = try container.decode(String.self, forKey: .group)
        epgChannelID = try container.decodeIfPresent(String.self, forKey: .epgChannelID)
        isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        providerName = try container.decodeIfPresent(String.self, forKey: .providerName)
        isCustomPlaylist = try container.decodeIfPresent(Bool.self, forKey: .isCustomPlaylist) ?? false
        providerID = try container.decodeIfPresent(UUID.self, forKey: .providerID)
    }

    /// Group key used when grouping channels by provider.
    public var providerGroupKey: String {
        providerName ?? "Unknown Provider"
    }

    /// Group key used when grouping channels by source (provider × group pair).
    public var sourceGroupKey: String {
        let provider = providerName ?? "Unknown"
        return "\(provider) — \(group)"
    }
}

extension Channel {
    /// Key of this channel's own provider's entries in `ProviderManager.epgData`.
    var scopedEPGKey: String? {
        providerID.map { "\($0.uuidString):\(epgKey)" }
    }

    static let streamEPGKeyPrefix = "stream:"

    /// Guide id: the panel's `epg_channel_id`, or `stream:<sent id>` when it is
    /// missing or empty (Xtream panels often send "" for channels without a guide).
    /// The prefix keeps a stream id from matching an unrelated guide with the same
    /// number; these keys are private to the account and never shared.
    var epgKey: String {
        epgChannelID.flatMap { $0.isEmpty ? nil : $0 } ?? Self.streamEPGKeyPrefix + sourceID
    }
}

extension Dictionary where Key == String, Value == [EPGEntry] {
    /// The channel's own provider's programmes if it has any, otherwise the
    /// shared entries under the bare id (mirrors Android's `epgFor`).
    func entries(for channel: Channel) -> [EPGEntry]? {
        if let key = channel.scopedEPGKey, let own = self[key], !own.isEmpty { return own }
        return self[channel.epgKey]
    }
}

extension Channel: Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .channel)
        ProxyRepresentation(exporting: \.name)
    }
}

extension UTType {
    /// Adagio Stream's exported UTI for cross-process drag-and-drop /
    /// share-sheet payloads.
    public static let channel = UTType(exportedAs: "com.adagiostream.channel")
}
