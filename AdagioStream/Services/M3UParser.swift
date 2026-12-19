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
                            let channel = parseChannel(
                                from: info, streamURL: streamURL, address: nextLine, extgrp: extgrp
                            )
                            channels.append(channel)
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

        return makingIDsUnique(channels)
    }

    /// Channels can share a `tvg-id` (or name and address). The first keeps the ID, so
    /// saved favorites still match; later ones get "#2", "#3"… as on Android. The
    /// counter skips IDs that another channel in the playlist already has.
    private static func makingIDsUnique(_ channels: [Channel]) -> [Channel] {
        var used = Set(channels.map(\.id))
        var seen = Set<String>()
        var lastCount: [String: Int] = [:]
        return channels.map { channel in
            guard !seen.insert(channel.id).inserted else { return channel }
            var count = lastCount[channel.id, default: 1] + 1
            while !used.insert("\(channel.id)#\(count)").inserted { count += 1 }
            lastCount[channel.id] = count
            return Channel(
                id: "\(channel.id)#\(count)",
                name: channel.name,
                streamURL: channel.streamURL,
                logoURL: channel.logoURL,
                group: channel.group,
                epgChannelID: channel.epgChannelID
            )
        }
    }

    /// ID of a channel without a `tvg-id`: the same on every load, and the same as
    /// Android's `UUID.nameUUIDFromBytes("<name>|<address>")`. The address can hold a
    /// login, so only a hash of it is kept. MD5 because that function uses it; this
    /// is an identifier, not a security check.
    private static func stableID(name: String, address: String) -> String {
        var bytes = Array(Insecure.MD5.hash(data: Data("\(name)|\(address)".utf8)))
        bytes[6] = (bytes[6] & 0x0F) | 0x30 // UUID version 3
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // UUID variant
        return NSUUID(uuidBytes: bytes).uuidString.lowercased()
    }

    /// `address` is the stream URL as written in the playlist.
    private static func parseChannel(
        from extinf: String, streamURL: URL, address: String, extgrp: String?
    ) -> Channel {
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

        return Channel(
            id: tvgID ?? stableID(name: idName, address: address),
            name: displayName,
            streamURL: streamURL,
            logoURL: logoURL,
            group: groupTitle ?? extgrp ?? "Uncategorized",
            epgChannelID: tvgID
        )
    }
}
