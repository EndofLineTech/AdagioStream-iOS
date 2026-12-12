import Foundation

/// Persistent file-based logger for debugging CarPlay and player issues.
/// Logs are written to the app's documents directory and can be exported via the share sheet.
public final class DebugLogger: @unchecked Sendable {
    public static let shared = DebugLogger()

    /// Controls whether log messages are written. Toggled via Settings.
    public var isEnabled: Bool {
        get { queue.sync { _isEnabled } }
        set { queue.sync { _isEnabled = newValue } }
    }
    private var _isEnabled = false

    private let queue = DispatchQueue(label: "com.adagiostream.debuglogger")
    private let maxFileSize: UInt64 = 2 * 1024 * 1024 // 2 MB
    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    public var logFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("adagiostream-debug.log")
    }

    private var previousLogFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("adagiostream-debug-prev.log")
    }

    /// Kept open for the process lifetime; reopened only after rotation or a
    /// write failure (e.g. the file was deleted out from under us).
    private var openHandle: FileHandle?
    /// Bytes written via `openHandle` since it was (re)opened, so `rotateIfNeeded`
    /// doesn't need to `stat` the file on every call.
    private var bytesWrittenSinceOpen: UInt64 = 0

    private init() {}

    // MARK: - Public API

    public func log(_ message: @autoclosure () -> String, category: Category = .general, file: String = #fileID, line: Int = #line) {
        guard isEnabled else { return }
        let timestamp = dateFormatter.string(from: Date())
        let fileName = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
        let redacted = Self.redactCredentials(message())
        let entry = "[\(timestamp)] [\(category.rawValue)] [\(fileName):\(line)] \(redacted)\n"

        queue.async { [self] in
            rotateIfNeeded()
            appendToFile(entry)
        }
    }

    /// Synchronous append for fatal events (uncaught exceptions). Blocks until
    /// the line is on disk so it survives the imminent termination, and ignores
    /// the isEnabled gate — a crash is always worth recording (bd a14).
    public func logCritical(_ message: String) {
        let timestamp = dateFormatter.string(from: Date())
        let entry = "[\(timestamp)] [FATAL] \(Self.redactCredentials(message))\n"
        queue.sync { [self] in
            rotateIfNeeded()
            appendToFile(entry)
        }
    }

    public func logFileSize() -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
              let size = attrs[.size] as? UInt64 else { return "0 KB" }
        if size < 1024 { return "\(size) B" }
        if size < 1024 * 1024 { return "\(size / 1024) KB" }
        return String(format: "%.1f MB", Double(size) / (1024 * 1024))
    }

    public func clearLogs() {
        queue.async { [self] in
            try? openHandle?.close()
            openHandle = nil
            bytesWrittenSinceOpen = 0
            try? FileManager.default.removeItem(at: logFileURL)
            try? FileManager.default.removeItem(at: previousLogFileURL)
        }
    }

    // MARK: - Categories

    public enum Category: String {
        case general = "GENERAL"
        case player = "PLAYER"
        case audioSession = "AUDIO"
        case carplay = "CARPLAY"
        case vlcState = "VLC"
        case interruption = "INTERRUPT"
        case remoteCommand = "REMOTE"
        case nowPlaying = "NOWPLAY"
        case call = "CALL"
        case timeShift = "TIMESHIFT"
        case sxm = "SXM"
        case imageCache = "IMGCACHE"
        case espn = "ESPN"
        case providers = "PROVIDERS"
    }

    // MARK: - Redaction

    /// Redacts provider credentials from log messages.
    /// Handles Xtream Codes stream URLs (`/live/user/pass/id.ext`), API URLs
    /// (`?username=...&password=...`), and Subsonic query params (`u=`, `t=`,
    /// `s=`, `p=`).
    public static func redactCredentials(_ message: String) -> String {
        var result = message
        // URL userinfo: scheme://user:pass@host → scheme://***@host
        result = result.replacingOccurrences(
            of: #"([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@\s]+@"#,
            with: "$1***@",
            options: .regularExpression
        )
        // Stream URLs: https://host:port/live/user/pass/id.ext → https://***/live/***/***/id.ext
        result = result.replacingOccurrences(
            of: #"(https?://)([^/\s]+)(/live/)([^/]+)/([^/]+)/"#,
            with: "$1***$3***/***/",
            options: .regularExpression
        )
        // Xtream movie/series: https://host:port/movie/user/pass/id.ext (host kept)
        result = result.replacingOccurrences(
            of: #"(https?://[^/\s]+/(?:movie|series)/)[^/\s]+/[^/\s]+/"#,
            with: "$1***/***/",
            options: .regularExpression
        )
        // Xtream bare path: https://host:port/user/pass/12345[.ext] (host kept).
        // ponytail: any host/a/b/<digits> shape matches; accepted over-redaction.
        result = result.replacingOccurrences(
            of: #"(https?://[^/\s]+/)[^/\s?]+/[^/\s?]+/(\d+(?:\.\w+)?)(?=[\s?"')]|$)"#,
            with: "$1***/***/$2",
            options: .regularExpression
        )
        // API URLs: https://host:port/player_api.php?username=...&password=...
        result = result.replacingOccurrences(
            of: #"(https?://)([^/\s]+)(/player_api\.php)"#,
            with: "$1***$3",
            options: .regularExpression
        )
        // Query params: username=...&password=...
        result = result.replacingOccurrences(
            of: #"username=[^&\s]+"#,
            with: "username=***",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"password=[^&\s]+"#,
            with: "password=***",
            options: .regularExpression
        )
        // Subsonic query params: u= (username), t= (token), s= (salt), p= (legacy password)
        result = result.replacingOccurrences(
            of: #"(?<=[?&])u=[^&\s]+"#,
            with: "u=***",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?<=[?&])t=[^&\s]+"#,
            with: "t=***",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?<=[?&])s=[^&\s]+"#,
            with: "s=***",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?<=[?&])p=[^&\s]+"#,
            with: "p=***",
            options: .regularExpression
        )
        // Audiobookshelf query param: token= (JWT access token on stream/cover URLs)
        result = result.replacingOccurrences(
            of: #"(?<=[?&])token=[^&\s]+"#,
            with: "token=***",
            options: .regularExpression
        )
        return result
    }

    /// Deprecated alias for `redactCredentials(_:)`. Kept for backward
    /// compatibility; new callers should use `redactCredentials`.
    @available(*, deprecated, renamed: "redactCredentials")
    public static func redactXtreamCodesCredentials(_ message: String) -> String {
        redactCredentials(message)
    }

    // MARK: - Private

    private func appendToFile(_ entry: String) {
        guard let data = entry.data(using: .utf8) else { return }
        if openHandle == nil {
            openHandle = openHandleForAppending()
        }
        guard let handle = openHandle else { return }
        do {
            try handle.write(contentsOf: data)
            bytesWrittenSinceOpen += UInt64(data.count)
        } catch {
            // File likely deleted/moved out from under us (e.g. clearLogs from
            // another process, or manual deletion) — reopen once and retry.
            try? handle.close()
            openHandle = openHandleForAppending()
            try? openHandle?.write(contentsOf: data)
            bytesWrittenSinceOpen += UInt64(data.count)
        }
    }

    /// Creates the log file with header/backup-exclusion if needed, then opens
    /// it for appending at end-of-file.
    private func openHandleForAppending() -> FileHandle? {
        let url = logFileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            // Exclude log files from iCloud/iTunes backups
            var resourceURL = url
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? resourceURL.setResourceValues(resourceValues)
            // Write a header with build info
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
            let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
            let header = "=== AdagioStream Debug Log === v\(version) (build \(build))\n\n"
            try? header.write(to: url, atomically: false, encoding: .utf8)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        bytesWrittenSinceOpen = handle.seekToEndOfFile()
        return handle
    }

    private func rotateIfNeeded() {
        guard bytesWrittenSinceOpen > maxFileSize else { return }

        try? openHandle?.close()
        openHandle = nil
        bytesWrittenSinceOpen = 0

        // Keep one previous log for context
        try? FileManager.default.removeItem(at: previousLogFileURL)
        try? FileManager.default.moveItem(at: logFileURL, to: previousLogFileURL)
    }
}
