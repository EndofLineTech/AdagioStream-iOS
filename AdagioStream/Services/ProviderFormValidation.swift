import Foundation

/// Pure, testable validation for the credential forms (beads_mobilemusic-uxb.3).
///
/// AddProviderView and WelcomeSetupView each had their own copy of the same
/// per-provider-type validation, gating a disabled Save/Add button with no
/// per-field feedback. This is the single decision function both views call,
/// so the truth table (which field is missing/invalid for which provider
/// type) is unit-tested without any SwiftUI dependency, and both views stay
/// in sync automatically.
enum ProviderFormValidation {

    /// The provider types that share the name + host + username/password
    /// shape. M3U has no username/password.
    enum ProviderKind {
        case m3u
        case xtreamCodes
        case subsonic
        case audiobookshelf
    }

    /// Per-field error captions; `nil` means that field is valid.
    struct Result: Equatable {
        var name: String?
        var host: String?
        var username: String?
        var password: String?

        var isValid: Bool {
            name == nil && host == nil && username == nil && password == nil
        }
    }

    static let allowedURLSchemes: Set<String> = ["http", "https"]

    static func validate(
        kind: ProviderKind,
        name: String,
        host: String,
        username: String,
        password: String
    ) -> Result {
        var result = Result()

        if name.trimmingCharacters(in: .whitespaces).isEmpty {
            result.name = "Name is required"
        }

        if !isValidURL(host.trimmingCharacters(in: .whitespacesAndNewlines), allowedSchemes: allowedURLSchemes) {
            result.host = "Enter a valid URL (http/https)"
        }

        switch kind {
        case .m3u:
            break
        case .xtreamCodes, .subsonic, .audiobookshelf:
            if username.isEmpty { result.username = "Username is required" }
            if password.isEmpty { result.password = "Password is required" }
        }

        return result
    }

    /// beads_mobilemusic-c0m: drives the non-blocking "http is unencrypted"
    /// warning on the Xtream, Navidrome and Audiobookshelf forms. Same rule as Android's
    /// `isHostCleartextHttp` (trimmed, case-insensitive `http://` prefix).
    static func isCleartextHTTP(_ host: String) -> Bool {
        host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http://")
    }

    /// Same copy is reused verbatim on Android.
    static let cleartextHTTPWarning =
        "This connection is not encrypted. Your credentials and library info could be visible on the network. Use https if your server supports it."

    /// Server/playlist URL as the user typed it, minus surrounding whitespace.
    /// Validation and every save path parse through here so they agree.
    static func trimmedURL(_ string: String) -> URL? {
        URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// True when `string` parses as a URL whose scheme (case-insensitive) is
    /// in `allowedSchemes`.
    static func isValidURL(_ string: String, allowedSchemes: Set<String>) -> Bool {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased() else { return false }
        return allowedSchemes.contains(scheme)
    }

    // MARK: - AddManualEntryView (different field shape, same URL-validation core)

    /// beads_mobilemusic-uxb.3: AddManualEntryView's stream-URL scheme
    /// allowlist is wider than the server forms (custom streams can be RTSP/
    /// RTMP/MMS, not just HTTP/HTTPS) and it rejected a bad scheme silently.
    static let manualEntryAllowedSchemes: Set<String> = ["http", "https", "rtsp", "rtmp", "mms"]

    /// Stream-URL scheme gate for URLs arriving from outside the forms (Share Extension).
    static func isAllowedStreamURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return manualEntryAllowedSchemes.contains(scheme)
    }

    /// Pops the head of the Share Extension queue and validates it. The head is
    /// always consumed, even when malformed or rejected, so one bad entry can't
    /// block every later share.
    static func consumeSharedURL(
        from pending: [[String: String]]
    ) -> (remaining: [[String: String]], entry: (name: String, url: URL)?) {
        guard let first = pending.first else { return (pending, nil) }
        let remaining = Array(pending.dropFirst())
        guard let urlString = first["url"],
              let url = URL(string: urlString),
              isAllowedStreamURL(url) else { return (remaining, nil) }
        return (remaining, (sharedEntryName(typed: first["name"], url: url), url))
    }

    /// The name of a shared stream: what the user typed, else its host, else "Shared Stream". Never the
    /// address, which can hold a login (beads_mobilemusic-lv2d, Android tkxx). Typed text holding the address
    /// or the login counts as no name: the share sheet can fill it with the address, and an older extension
    /// queued the address as the name.
    static func sharedEntryName(typed: String?, url: URL) -> String {
        let typed = typed?.trimmingCharacters(in: .whitespaces) ?? ""
        // ponytail: a very short user name (`a`) sends most typed names to the host; safe side of the trade.
        let secrets = [url.absoluteString, url.user(percentEncoded: false), url.user(percentEncoded: true),
                       url.password(percentEncoded: false), url.password(percentEncoded: true)]
        let leaks = secrets.contains { secret in
            guard let secret, !secret.isEmpty else { return false }
            return typed.range(of: secret, options: .caseInsensitive) != nil
        }
        return typed.isEmpty || leaks ? url.displayHost ?? "Shared Stream" : typed
    }

    struct ManualEntryResult: Equatable {
        var name: String?
        var url: String?
        var group: String?

        var isValid: Bool { name == nil && url == nil && group == nil }
    }

    static func validateManualEntry(name: String, url: String, hasGroup: Bool) -> ManualEntryResult {
        var result = ManualEntryResult()

        if name.trimmingCharacters(in: .whitespaces).isEmpty {
            result.name = "Name is required"
        }

        let trimmedURL = url.trimmingCharacters(in: .whitespaces)
        if trimmedURL.isEmpty {
            result.url = "Stream URL is required"
        } else if !isValidURL(trimmedURL, allowedSchemes: manualEntryAllowedSchemes) {
            result.url = "Enter a valid URL (http/https/rtsp/rtmp/mms)"
        }

        if !hasGroup {
            result.group = "Choose a group"
        }

        return result
    }
}
