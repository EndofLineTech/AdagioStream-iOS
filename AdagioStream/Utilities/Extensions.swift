import Foundation

// MARK: - Networking

/// Shared retry-once-on-5xx-with-delay helper used by `XtreamCodesAPI` and
/// `NavidromeAPI`. Both clients hand-rolled the identical "sleep then retry
/// once" gate for transient server errors (beads_mobilemusic-t96.5); this is
/// only the byte-identical intent — each client still owns its own request
/// plumbing and error types.
enum RetryOnServerError {
    /// Returns `true` if the caller should retry: this is the first attempt
    /// and the status code is a 5xx. Callers are responsible for sleeping
    /// `delay` themselves before retrying (see `wait(_:)`).
    static func shouldRetry(attempt: Int, statusCode: Int) -> Bool {
        attempt == 1 && (500...599).contains(statusCode)
    }

    /// Sleeps for `delay` before a retry. Tests pass `.zero` to skip the wait.
    static func wait(_ delay: Duration) async {
        try? await Task.sleep(for: delay)
    }
}

// MARK: - Int (duration)

extension Int {
    /// Formats a track duration in seconds as `m:ss`, rolling over to
    /// `h:mm:ss` once the duration reaches an hour. Shared by all
    /// track-duration displays; see beads_mobilemusic-t96.2.
    public var durationString: String {
        let h = self / 3600
        let m = (self % 3600) / 60
        let s = self % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        } else {
            return String(format: "%d:%02d", m, s)
        }
    }
}

// MARK: - Date

extension Date {
    /// Locale-aware short time string (e.g. `"3:45 PM"`).
    public var shortTimeString: String { ShortTimeFormatter.shared.string(from: self) }

    /// Locale-aware medium-date + short-time string (e.g. `"Apr 25, 2026 at 3:45 PM"`).
    public var mediumDateTimeString: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: self)
    }
}

// MARK: - String

extension String {
    /// Extracts a quoted attribute value from an M3U `#EXTINF` line.
    /// e.g. `tvg-id="channel1"` → `"channel1"`. Returns `nil` if the
    /// attribute is missing or empty.
    public func extractAttribute(_ key: String) -> String? {
        guard let range = range(of: "\(key)=\"") else { return nil }
        let start = range.upperBound
        guard let endRange = self[start...].range(of: "\"") else { return nil }
        let value = String(self[start..<endRange.lowerBound])
        return value.isEmpty ? nil : value
    }
}

// MARK: - URL

extension URL {
    /// What the log may know of this address: scheme, host, port and a common file
    /// extension (`http://h:8080 (.ts)`). Never the path, which can hold a login.
    public var redactedForLog: String {
        DebugLogger.loggedAddress(absoluteString)
    }

    /// What a screen may show of this address: its host alone, as written (`tv.example.com`, `[2001:db8::1]`),
    /// read the same way as `redactedForLog`. Nil without a host, or when an `@` after the host makes it
    /// unclear where a password ends. Matches Android `UrlSanitizer.host`, which ends the host at a `\`
    /// (URL encodes it to `%5C`, so a `\` in the login also gives no host).
    public var displayHost: String? {
        guard let parts = AddressParts(absoluteString),
              !(parts.path + parts.query + parts.fragment).unicodeScalars.contains("@"),
              parts.login.range(of: "%5C", options: .caseInsensitive) == nil else { return nil }
        let host = parts.host.hasPrefix("[") ? parts.host.prefix { $0 != "]" } + "]" : parts.host.prefix { $0 != ":" }
        return host.isEmpty ? nil : String(host)
    }

    /// Builds an Xtream Codes API URL with the given action and optional
    /// extra parameters layered onto the existing query string.
    public func xtreamCodesURL(
        username: String,
        password: String,
        action: String,
        params: [String: String] = [:]
    ) -> URL? {
        var components = URLComponents(url: self, resolvingAgainstBaseURL: false)
        components?.path = Constants.XtreamCodes.apiPath
        var queryItems = [
            URLQueryItem(name: "username", value: username),
            URLQueryItem(name: "password", value: password),
        ]
        if !action.isEmpty {
            queryItems.append(URLQueryItem(name: "action", value: action))
        }
        for (key, value) in params {
            queryItems.append(URLQueryItem(name: key, value: value))
        }
        components?.queryItems = queryItems
        return components?.url
    }
}

/// Caches the short-time `DateFormatter` and drops it when the locale (which
/// also covers the 12/24-hour setting) or the time zone changes while running.
private final class ShortTimeFormatter: @unchecked Sendable {
    static let shared = ShortTimeFormatter()

    private let lock = NSLock()
    private var formatter: DateFormatter?
    private var observers: [NSObjectProtocol] = []

    private init() {
        observers = [NSLocale.currentLocaleDidChangeNotification, .NSSystemTimeZoneDidChange]
            .map { NotificationCenter.default.addObserver(forName: $0, object: nil, queue: nil) { [weak self] _ in
                self?.reset()
            } }
    }

    private func reset() { lock.withLock { formatter = nil } }

    func string(from date: Date) -> String {
        lock.withLock {
            if formatter == nil {
                let f = DateFormatter()
                f.timeStyle = .short
                formatter = f
            }
            return formatter!.string(from: date)
        }
    }
}
