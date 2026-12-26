import Foundation

public struct M3UExporter {
    public static func export(_ playlist: CustomPlaylist) -> String {
        var lines = ["#EXTM3U"]

        for group in playlist.groups {
            for entry in group.entries {
                var extinf = "#EXTINF:-1"
                if let logoURL = entry.logoURL {
                    extinf += " tvg-logo=\"\(logoURL.absoluteString)\""
                }
                extinf += " group-title=\"\(group.name)\",\(entry.name)"
                lines.append(extinf)
                lines.append(entry.streamURL.absoluteString)
            }
        }

        return lines.joined(separator: "\n")
    }

    /// Copy of the warning before a file with a login is shared, word for word Android's (parity-ycn).
    static let shareLoginsTitle = "Share with Logins?"
    static let shareLoginsMessage = "This file includes your login for these streams. Only share it with people you trust."

    /// Whether any line of `m3u`, a file from `export`, holds a login (user info, an Xtream `/live/<user>/<pass>` path,
    /// a login query). `#EXTINF` lines too, as a logo address or a name can hold one (parity-ycn, Android `m3uHoldsLogin`).
    static func holdsLogin(_ m3u: String) -> Bool {
        m3u.split(whereSeparator: \.isNewline).contains { DebugLogger.holdsLogin(String($0)) }
    }

    public static func exportToFile(_ playlist: CustomPlaylist) throws -> URL {
        let content = export(playlist)
        let sanitized = playlist.name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let filename = "\(sanitized).m3u"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
