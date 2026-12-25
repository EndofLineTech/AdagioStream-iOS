import CryptoKit
import Foundation

public struct M3UParser {
    enum ParseError: Error, LocalizedError {
        case invalidFormat
        case networkError(Error)

        var errorDescription: String? {
            switch self {
            case .invalidFormat: return "Invalid M3U format"
            case .networkError(let error): return "Network error: \(error.localizedDescription)"
            }
        }
    }

    public static func parse(from url: URL) async throws -> [Channel] {
        let data: Data
        if url.isFileURL {
            data = try Data(contentsOf: url)
        } else {
            let (downloaded, _) = try await URLSession.shared.data(from: url)
            data = downloaded
        }

        guard let content = String(data: data, encoding: .utf8) else {
            throw ParseError.invalidFormat
        }

        return parse(content: content)
    }

    public static func parse(content: String) -> [Channel] {
        let lines = content.components(separatedBy: .newlines)
        var channels: [Channel] = []
        var legacy: [String] = []

        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)

            if line.hasPrefix("#EXTINF:") {
                let info = line
                var extgrp: String?

                // Find the next non-empty, non-comment line for the URL
                i += 1
                while i < lines.count {
                    let nextLine = lines[i].trimmingCharacters(in: .whitespaces)
                    if !nextLine.isEmpty && !nextLine.hasPrefix("#") {
                        if let streamURL = URL(string: nextLine),
                           let scheme = streamURL.scheme?.lowercased(),
                           ["http", "https", "rtsp", "rtmp", "mms"].contains(scheme) {
                            let parsed = parseChannel(
                                from: info, streamURL: streamURL, address: nextLine, extgrp: extgrp
                            )
                            channels.append(parsed.channel)
                            legacy.append(parsed.legacyID)
                        }
                        break
                    }
                    if nextLine.hasPrefix("#EXTGRP:") {
                        extgrp = String(nextLine.dropFirst("#EXTGRP:".count)).trimmingCharacters(in: .whitespaces)
                    }
                    i += 1
                }
            }
            i += 1
        }

        return makingIDsUnique(channels, legacy: legacy)
    }

    /// Channels can share a `tvg-id` (or name and address). The first keeps the ID, so
    /// saved favorites still match; later ones get "#2", "#3"… as on Android. The
    /// counter skips IDs that another channel in the playlist already has.
    private static func uniqueIDs(_ ids: [String]) -> [String] {
        var used = Set(ids)
        var seen = Set<String>()
        var lastCount: [String: Int] = [:]
        return ids.map { id in
            guard !seen.insert(id).inserted else { return id }
            var count = lastCount[id, default: 1] + 1
            while !used.insert("\(id)#\(count)").inserted { count += 1 }
            lastCount[id] = count
            return "\(id)#\(count)"
        }
    }

    /// `channels` carry their tvg-id or new ID; `legacy` the IDs the release before them gave. Each list
    /// gets its own "#n" pass, as that release did.
    private static func makingIDsUnique(_ channels: [Channel], legacy: [String]) -> [Channel] {
        let ids = uniqueIDs(channels.map(\.id))
        let legacyIDs = uniqueIDs(legacy)
        return channels.indices.map { i in
            let channel = channels[i]
            var unique = Channel(
                id: ids[i],
                name: channel.name,
                streamURL: channel.streamURL,
                logoURL: channel.logoURL,
                group: channel.group,
                epgChannelID: channel.epgChannelID
            )
            unique.legacyID = channel.epgChannelID == nil ? legacyIDs[i] : nil
            return unique
        }
    }

    /// ID of a channel without a `tvg-id` (docs/design/channel-id-scheme.md, the same on Android):
    /// a hash of the name and `addressKey`, which holds no login, so a password change keeps it.
    static func channelID(name: String, address: String) -> String {
        let digest = SHA256.hash(data: Data("m3u2\u{0}\(name)\u{0}\(addressKey(address))".utf8))
        return "m3u2-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Host, port and last path segment of `address`; spec section 1, step by step. On Unicode
    /// scalars, as Android works on UTF-16 units: all separators are ASCII, so both agree.
    static func addressKey(_ address: String) -> String {
        let blank: Set<Unicode.Scalar> = [" ", "\t", "\r", "\n"]
        var s = Array(address.unicodeScalars)
        // 1. Trim.
        while let first = s.first, blank.contains(first) { s.removeFirst() }
        while let last = s.last, blank.contains(last) { s.removeLast() }
        // 2. Cut at the first ? or #.
        if let cut = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { s.removeSubrange(cut...) }
        // 3. Drop up to and including the first "://".
        let separator: [Unicode.Scalar] = [":", "/", "/"]
        if let start = s.indices.first(where: { s[$0...].starts(with: separator) }) { s.removeSubrange(...(start + 2)) }
        // 4. Authority up to the first /, path from it.
        let slash = s.firstIndex(of: "/") ?? s.endIndex
        var authority = s[..<slash]
        let path = s[slash...]
        // 5. Drop up to the last @, lower-case A–Z only.
        if let at = authority.lastIndex(of: "@") { authority = authority[(at + 1)...] }
        let lowered = authority.map { ("A"..."Z").contains($0) ? Unicode.Scalar($0.value + 32)! : $0 }
        // 6. After the path's final /.
        let last = path.lastIndex(of: "/").map { path[($0 + 1)...] } ?? []
        // 7.
        var key = String.UnicodeScalarView()
        key.append(contentsOf: lowered)
        key.append("/")
        key.append(contentsOf: last)
        return String(key)
    }

    /// The ID the release before `channelID` gave a channel without a `tvg-id`, as Android's
    /// `UUID.nameUUIDFromBytes("<name>|<address>")`. It hashes the login, so it is only made to
    /// move saved IDs, in memory (spec section 3); MD5 because that function uses it.
    private static func legacyID(name: String, address: String) -> String {
        var bytes = Array(Insecure.MD5.hash(data: Data("\(name)|\(address)".utf8)))
        bytes[6] = (bytes[6] & 0x0F) | 0x30 // UUID version 3
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // UUID variant
        return NSUUID(uuidBytes: bytes).uuidString.lowercased()
    }

    /// `address` is the stream URL as written in the playlist. `legacyID` is the tvg-id or the old ID.
    private static func parseChannel(
        from extinf: String, streamURL: URL, address: String, extgrp: String?
    ) -> (channel: Channel, legacyID: String) {
        let tvgID = extinf.extractAttribute("tvg-id")
        let tvgName = extinf.extractAttribute("tvg-name")
        let tvgLogo = extinf.extractAttribute("tvg-logo")
        let groupTitle = extinf.extractAttribute("group-title")

        // Channel name is after the last comma in the EXTINF line
        let displayName: String
        if let commaRange = extinf.range(of: ",", options: .backwards) {
            displayName = String(extinf[commaRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        } else {
            displayName = tvgName ?? "Unknown Channel"
        }

        let logoURL: URL? = tvgLogo.flatMap { URL(string: $0) }

        let hasTvgName = tvgName?.trimmingCharacters(in: .whitespaces).isEmpty == false
        let idName = hasTvgName ? tvgName ?? displayName : displayName

        let channel = Channel(
            id: tvgID ?? channelID(name: idName, address: address),
            name: displayName,
            streamURL: streamURL,
            logoURL: logoURL,
            group: groupTitle ?? extgrp ?? "Uncategorized",
            epgChannelID: tvgID
        )
        return (channel, tvgID ?? legacyID(name: idName, address: address))
    }
}
