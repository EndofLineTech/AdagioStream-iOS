import Foundation

/// What the Now Playing widget shows (docs/design/ios-now-playing-widget.md).
/// The app writes it to the App Group and the widget reads it, so it must never
/// hold a stream address, an account detail or an image address.
/// Compiled into the app and the widget.
struct NowPlayingSnapshot: Codable, Equatable {
    /// nil shows `Not Playing`.
    var title: String?
    var status = ""
    var isPlaying = false
    /// A small PNG, nil shows the app icon.
    var artwork: Data?

    static let widgetKind = "NowPlayingWidget"
    static let notPlaying = NowPlayingSnapshot()

    var displayTitle: String { title ?? "Not Playing" }

    /// VoiceOver's text for everything but the button.
    var spokenText: String {
        guard title != nil else { return displayTitle }
        return ["Now Playing", displayTitle, status].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    // MARK: Player state

    /// The state table (spec §2). Paused radio says `Paused`, without the saved
    /// time, and radio behind live says `Playing`: iOS limits how often a widget
    /// reloads, so a running time would be wrong most of the time.
    static func make(title: String?, isPlaying: Bool, isBuffering: Bool, error: String?, artwork: Data?) -> NowPlayingSnapshot {
        // Stopping leaves the last error behind.
        guard let title else { return .notPlaying }
        let status: String
        if isPlaying {
            status = "Playing"
        } else if let error {
            status = withoutAddresses(error) ?? "Stream playback error"
        } else {
            status = isBuffering ? "Buffering..." : "Paused"
        }
        return NowPlayingSnapshot(title: withoutAddresses(title) ?? Constants.appName, status: status, isPlaying: isPlaying, artwork: artwork)
    }

    /// Drops words that hold an address or a login: a shared stream without a name
    /// is named after its address. nil when nothing is left.
    private static func withoutAddresses(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).filter { word in
            if word.contains("://") { return false }
            guard let colon = word.firstIndex(of: ":"), let at = word.lastIndex(of: "@") else { return true }
            return colon > at
        }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    // MARK: File

    /// nil when the app isn't signed for the App Group.
    static var appGroupURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Constants.AppGroup.identifier)?
            .appendingPathComponent("now-playing-widget.plist")
    }

    /// The widget also updates while the phone is locked.
    static let writingOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    static func load(from url: URL?) -> NowPlayingSnapshot? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(NowPlayingSnapshot.self, from: data)
    }

    func save(to url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(self).write(to: url, options: Self.writingOptions)
    }
}
