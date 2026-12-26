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
        StorageLocation.documents.appendingPathComponent("adagiostream-debug.log")
    }

    private var previousLogFileURL: URL {
        StorageLocation.documents.appendingPathComponent("adagiostream-debug-prev.log")
    }

    private var sharedLogFileURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(logFileURL.lastPathComponent)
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
            try? FileManager.default.removeItem(at: sharedLogFileURL)
        }
    }

    /// A copy of the log for sharing with its logins hidden again: older versions of the app hid fewer.
    /// Nil if there is no log or the copy can't be written.
    public func shareableLogFile() async -> URL? {
        await Task.detached { [self] in
            guard let data = queue.sync(execute: { try? Data(contentsOf: logFileURL) }) else { return nil }
            // Not a failable initializer: one broken byte must not stop the copy.
            // swiftlint:disable:next optional_data_string_conversion
            let text = Self.redactCredentials(String(decoding: data, as: UTF8.self))
            do {
                try Data(text.utf8).write(to: sharedLogFileURL, options: .atomic)
                return sharedLogFileURL
            } catch {
                return nil
            }
        }.value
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

    /// Hides logins in a text nobody here wrote: a server's message, an exception, a log line. The second line of
    /// defence: our own log calls use `URL.redactedForLog` and `Error.redactedForLog`, which need no guessing.
    /// A very long line is cut, because ICU gives up on some patterns then.
    public static func redactCredentials(_ message: String) -> String {
        let text = message as NSString
        guard text.length > maxLength else { return hideLogins(message) }
        let lineBreaks = CharacterSet(charactersIn: "\r\n")
        var result = ""
        var start = 0
        while start < text.length {
            let window = NSRange(location: start, length: min(maxLength, text.length - start))
            var end = NSMaxRange(window)
            var next = end
            if end < text.length {
                let lineBreak = text.rangeOfCharacter(from: lineBreaks, options: .backwards, range: window)
                if lineBreak.location != NSNotFound {
                    end = NSMaxRange(lineBreak)
                    next = end
                } else {
                    let space = text.rangeOfCharacter(from: .whitespaces, options: .backwards, range: window)
                    let lineEnd = text.rangeOfCharacter(from: lineBreaks, range: NSRange(location: end, length: text.length - end))
                    end = space.location == NSNotFound ? start : space.location
                    next = lineEnd.location == NSNotFound ? text.length : lineEnd.location
                }
            }
            result += hideLogins(text.substring(with: NSRange(location: start, length: end - start)))
            if next != end { result += " … (cut)" }
            start = next
        }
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

    /// Opens the log for appending at end-of-file, after `prepareLogFile`.
    private func openHandleForAppending() -> FileHandle? {
        prepareLogFile()
        guard let handle = try? FileHandle(forWritingTo: logFileURL) else { return nil }
        bytesWrittenSinceOpen = (try? handle.seekToEnd()) ?? 0
        return handle
    }

    /// For the crash reporter's signal handler, which can only use a plain file descriptor. -1 if it can't be opened.
    func openDescriptorForAppending() -> Int32 {
        queue.sync {
            prepareLogFile()
            return open(logFileURL.path, O_WRONLY | O_APPEND)
        }
    }

    /// Creates the log if needed, gives an empty one its header, and leaves both log files out of backups: whoever made
    /// them, this or an older version, may not have.
    private func prepareLogFile() {
        let url = logFileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        // Written in place: the crash reporter may hold the file open.
        if let handle = try? FileHandle(forWritingTo: url) {
            if (try? handle.seekToEnd()) == 0 {
                let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
                let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
                try? handle.write(contentsOf: Data("=== AdagioStream Debug Log === v\(version) (build \(build))\n\n".utf8))
            }
            try? handle.close()
        }
        for file in [url, previousLogFileURL] {
            var file = file
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? file.setResourceValues(values)
        }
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

// MARK: - Addresses

/// The parts of an address. Nil if it has none, or if it's unclear where its password ends.
struct AddressParts {
    let scheme, login, host, path, query, fragment: String

    private static let pattern = DebugLogger.pattern(
        #"^([a-z][a-z0-9+.-]*)://((?>[^/?#\s]*@)?+)((?:\[[0-9a-f:.]+\]|[\w.*-]*+)(?::\d{1,5})?+)(?![\w@%]|:.)([^?#]*)(\?[^#]*)?(#.*)?"#)

    init?(_ address: String) {
        guard let match = Self.pattern.firstMatch(in: address, range: NSRange(location: 0, length: address.utf16.count)) else { return nil }
        func group(_ i: Int) -> String {
            match.range(at: i).location == NSNotFound ? "" : (address as NSString).substring(with: match.range(at: i))
        }
        (scheme, login, host, path, query, fragment) = (group(1), group(2), group(3), group(4), group(5), group(6))
    }
}

extension DebugLogger {
    static let knownExtensions = "ts|m3u8?|mp[34]|mpd|aac|m4[abv]|mkv|ogg|opus|flac|wav|pls|xspf|asx|xml|json|php|png|jpe?g|gif|webp|svg"
    private static let knownExtensionPattern = pattern(#"\.("# + knownExtensions + #")(?![a-z0-9])"#)

    /// What the log may know of an address: scheme, host, port and a common file extension. `http://h:8080 (.ts)`
    static func loggedAddress(_ address: String) -> String {
        guard let parts = AddressParts(address) else {
            return address.range(of: "://").map { _ in "http://***" } ?? "***"
        }
        // An unencoded / ? or # in a password makes its first part look like the host.
        guard !(parts.path + parts.query + parts.fragment).unicodeScalars.contains("@") else { return "\(parts.scheme)://***" }
        let name = parts.path.unicodeScalars.split(separator: "/").last.map { String($0) } ?? ""
        let known = knownExtensionPattern.firstMatch(in: name, range: NSRange(location: 0, length: name.utf16.count))
        let suffix = known.map { " (\((name as NSString).substring(with: $0.range).lowercased()))" } ?? ""
        return "\(parts.scheme)://\(parts.host)\(suffix)"
    }
}

extension Error {
    /// For the log, without the address that a failed request's error carries in its userInfo.
    var redactedForLog: String {
        if self is DecodingError { return String(describing: self) }
        let mirror = Mirror(reflecting: self)
        guard mirror.displayStyle == .enum else {
            let error = self as NSError
            return "\(error.domain) \(error.code): \(error.localizedDescription)"
        }
        guard let value = mirror.children.first, let inner = value.value as? Error else { return String(describing: self) }
        return "\(value.label ?? "error")(\(inner.redactedForLog))"
    }
}

// MARK: - Hiding logins in a text

/// Text is split by Unicode scalars, never by Character: Swift joins "/" and a combining accent after it to one.
extension DebugLogger {
    fileprivate static let maxLength = 16_000
    private static let maxDecodeDepth = 3

    fileprivate static func pattern(_ pattern: String) -> NSRegularExpression {
        // Constants, each used by the tests.
        try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }

    /// Looked for at the end of a longer name too: access_token, apikey, x-plex-token.
    private static let names = "username|user_name|password|passwd|pass|pwd|pw|user|usr|login|token|auth|secret|jwt"
    /// Only as a whole name. With Subsonic's u, t, s, p and a single sign-on's one-time code.
    private static let shortNames = "u|t|s|p|st|code|code_verifier|mac|sid|session|hash"

    private static let parameterPattern = pattern("((?:(?:\(names)|key|sig|signature|jsessionid)|[?&;](?:\(shortNames)))=)" + #"[^&\s]+"#)

    /// A field of a JSON body, also inside an escaped one. The value runs to its closing quote, past up to 20 escaped ones.
    private static let jsonFieldPattern = pattern(
        "((?:\(names)|api_?key|mac|sid|session|hash)" + #"\\*+"\s*+:\s*+)(?:(\\*+")[^"\r\n]*+(?:(?<=\\)"[^"\r\n]*+){0,20}|[^"\s,{\[\]\}\\]+)"#)

    /// Xtream's `/<kind>/<user>/<pass>/<id>`, up to the id also past spaces in the password.
    /// ponytail: any /live/... is cut short; accepted, it's a log.
    private static let xtreamPathPattern = pattern(#"(/(?:live|movie|series|timeshift)/)(?:[^\r\n]{1,256}?/\d+(?![a-z0-9]))?\S*"#)

    /// The lookbehind keeps this linear on long words.
    private static let addressPattern = pattern(#"(?<![a-z0-9+.-])[a-z][a-z0-9+.-]*://\S*"#)

    /// `<user>/<pass>/<id>` without a scheme. ponytail: hides dates (2024/01/15) too; accepted.
    private static let barePathPattern = pattern(#"(?<![^\s/])[^\s/]+/+[^\s/]+/+\d+(?![a-z0-9])\S*"#)

    /// `user:pass@host` without a scheme. Must start a token, so `ssh deploy@host:path` is left alone.
    private static let userInfoPattern = pattern(#"(?<![^\s=,;|("'<\[])[\w.%~+@-]+:\S{0,256}@(?=[\w\[])"#)

    private static let headerPattern = pattern(#"((?:Authorization\W{1,10}Basic|Bearer)\s+)\S+"#)

    /// JSON's `\/`, escaped any number of times, and `\u0026` and the like for `# % & / : = ? @`, and Gson's `' < >`
    /// (as Android i950).
    private static let escapedSlashPattern = pattern(#"(?<!\\)\\++/"#)
    private static let escapedDelimiterPattern = pattern(#"(?<!\\)\\++u00(2[3567f]|3[acdef]|40)"#)
    private static let tokenPattern = pattern(#"\S+"#)

    /// Whether `text` holds a login, as Android's `UrlSanitizer.redact(text) != text`: an address without one is kept
    /// whole here, where the log keeps only its host. For the warning before an M3U is shared (parity-ycn).
    static func holdsLogin(_ text: String) -> Bool {
        hideLogins(text, keepAddresses: true) != text
    }

    // Android's rules, for `holdsLogin` only: the log keeps its own, which hide more (parity-ycn).

    /// Android's login names: the long ones also at the end of a longer name (`apikey`), the short ones after anything
    /// but a letter or digit (`x_sid`), Subsonic's only as a whole query parameter.
    private static let shareParameterPattern = pattern(
        #"((?:username|password|passwd|pass|pwd|user|token|key|auth|api_key|sig|signature|jsessionid|"#
            + #"(?<![a-z0-9])(?:mac|pw|login|usr|user_name|sid|session|hash|st|jwt))=)[^&\s]+"#
            + #"|([?&;](?:u|t|s|p|code|code_verifier)=)[^&\s]*"#)

    /// Android's Xtream `/<kind>/<user>/<pass>`; with a `?` or space in the login, only before a stream id.
    private static let shareXtreamPathPattern = pattern(
        #"/(?:live|movie|series|timeshift)/+(?:[^/\s]+/+[^/\s?]+|[^/\r\n]++/++[^/\r\n]++(?=/++\d++(?![a-z0-9])))"#)

    /// Android's `user:pass@`: right after a scheme; after one with a `/ ? #` in the password; and without one.
    private static let shareUserInfoPatterns = [
        pattern(#"(?<![a-z0-9+.-])[a-z][a-z0-9+.-]*://[^/?#\s]+@"#),
        pattern(#"(?<=://)[^/?#\s:@]+:(?:(?!\d{1,5}(?:[/?\s]|$))\S{0,256}@|\d{1,5}[/?]\S{0,256}@(?=[\w.-]+[/?#:]))"#),
        pattern(#"(?<![^\s=,;|("'<\[])[\w.%~+@-]+:[^\s/?#]{0,256}@(?=[\w\[])"#),
    ]

    /// From a `/` to the query, looked at by `barePathHoldsLogin`.
    private static let sharePathPattern = pattern(#"/[^\s?]*"#)
    private static let streamIDPattern = pattern(#"^\d++(?![a-z0-9])"#)
    private static let closedStreamIDPattern = pattern(#"^\d++[a-z0-9_.-]*+[^a-z0-9_.-]"#)

    /// Android's `hideBarePath`: two folders before a stream id that ends the address, the host never one of them.
    private static func hideBarePaths(_ text: String) -> String {
        replace(sharePathPattern, in: text) { match in
            let start = match.result.range.location
            let afterScheme = match[0].hasPrefix("//") && start > 0 && match.text.character(at: start - 1) == UInt16(UInt8(ascii: ":"))
            return barePathHoldsLogin(match[0], afterScheme: afterScheme) ? "***" : match[0]
        }
    }

    private static func barePathHoldsLogin(_ path: String, afterScheme: Bool) -> Bool {
        let segments = path.components(separatedBy: "/")
        var dirs = 0
        var hostNext = afterScheme
        for (i, segment) in segments.enumerated() {
            if segment.isEmpty {
                if i > 0, segments[i - 1].hasSuffix(":") { hostNext = true }
                continue
            }
            if hostNext {
                hostNext = false
                dirs = 0
                continue
            }
            if dirs >= 2, endsAddress(segments, i) { return true }
            dirs += 1
        }
        return false
    }

    private static func endsAddress(_ segments: [String], _ i: Int) -> Bool {
        func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
            pattern.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
        }
        guard matches(streamIDPattern, segments[i]) else { return false }
        if matches(closedStreamIDPattern, segments[i]) { return true }
        guard let next = segments[(i + 1)...].first(where: { !$0.isEmpty }) else { return true }
        let letterOrDigit = CharacterSet.letters.union(.decimalDigits)
        let first = next.unicodeScalars.first!
        return !(letterOrDigit.contains(first) || "-_.~%".unicodeScalars.contains(first))
            || !next.unicodeScalars.contains(where: letterOrDigit.contains)
    }

    /// A percent-encoded address matches none of the patterns, so each token with a `%` is decoded and looked at
    /// again, and replaced only if that hid something. `keepAddresses`: an address with no login is left as it is.
    private static func hideLogins(_ text: String, depth: Int = 0, keepAddresses: Bool = false) -> String {
        var result = text
        if result.utf8.contains(UInt8(ascii: "\\")) {
            result = replace(escapedDelimiterPattern, in: result) { match in
                UInt8(match[1], radix: 16).map { String(UnicodeScalar($0)) } ?? match[0]
            }
            result = replace(escapedSlashPattern, in: result) { _ in "/" }
        }
        // First the fields, whose values can hold spaces: the patterns after it take the rest of a word.
        result = replace(jsonFieldPattern, in: result) { "\($0[1])\($0[2])***" }
        result = keepAddresses
            ? replace(shareXtreamPathPattern, in: result) { _ in "/***" }
            : replace(xtreamPathPattern, in: result) { "\($0[1])***" }
        if keepAddresses {
            for userInfo in shareUserInfoPatterns { result = replace(userInfo, in: result) { _ in "***@" } }
        } else {
            result = replace(addressPattern, in: result) { loggedAddress($0[0]) }
            result = replace(userInfoPattern, in: result) { _ in "***@" }
        }
        if keepAddresses {
            result = hideBarePaths(result)
            result = replace(shareParameterPattern, in: result) { "\($0[1])\($0[2])***" }
        } else {
            result = replace(barePathPattern, in: result) { _ in "***" }
            result = hideParameters(result)
        }
        result = replace(headerPattern, in: result) { "\($0[1])***" }
        guard depth < maxDecodeDepth, result.utf8.contains(UInt8(ascii: "%")) else { return result }
        return replace(tokenPattern, in: result) { token in
            guard token[0].utf8.contains(UInt8(ascii: "%")) else { return token[0] }
            let decoded = percentDecode(token[0])
            let hidden = hideLogins(decoded, depth: depth + 1, keepAddresses: keepAddresses)
            return hidden == decoded ? token[0] : hidden
        }
    }

    static func hideParameters(_ text: String) -> String {
        replace(parameterPattern, in: text) { "\($0[1])***" }
    }

    /// Valid `%XX` are decoded, anything else (a stray `%`, `%zz`, a cut-off `%2`) stays, so one bad escape can't shield
    /// the rest. Spaces and control characters are escaped: they would end a match early, or forge a log line.
    private static func percentDecode(_ text: String) -> String {
        func hex(_ byte: UInt8) -> UInt8? { Character(UnicodeScalar(byte)).hexDigitValue.map(UInt8.init) }
        let bytes = Array(text.utf8)
        var decoded: [UInt8] = []
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%"), i + 2 < bytes.count, let high = hex(bytes[i + 1]), let low = hex(bytes[i + 2]) {
                decoded.append(high * 16 + low)
                i += 3
            } else {
                decoded.append(bytes[i])
                i += 1
            }
        }
        var result = String.UnicodeScalarView()
        // swiftlint:disable:next optional_data_string_conversion
        for scalar in String(decoding: decoded, as: UTF8.self).unicodeScalars {
            if scalar.properties.generalCategory == .control || scalar.properties.isWhitespace {
                result.append(contentsOf: String(format: #"\u%04x"#, scalar.value).unicodeScalars)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    struct Match {
        let result: NSTextCheckingResult
        let text: NSString

        /// The text of a group, empty if it took no part.
        subscript(_ group: Int) -> String {
            let range = result.range(at: group)
            return range.location == NSNotFound ? "" : text.substring(with: range)
        }
    }

    /// `replacingOccurrences` returns the text as it was when ICU gives up on a pattern. This hides all of it then.
    static func replace(_ pattern: NSRegularExpression, in text: String, with replacement: (Match) -> String) -> String {
        let source = text as NSString
        let result = NSMutableString()
        var end = 0
        var failed = false
        let all = NSRange(location: 0, length: source.length)
        pattern.enumerateMatches(in: text, options: .reportCompletion, range: all) { match, flags, stop in
            if flags.contains(.internalError) {
                failed = true
                stop.pointee = true
            }
            guard let match, !failed else { return }
            result.append(source.substring(with: NSRange(location: end, length: match.range.location - end)))
            result.append(replacement(Match(result: match, text: source)))
            end = NSMaxRange(match.range)
        }
        if failed { return "***" }
        guard end > 0 else { return text }
        result.append(source.substring(from: end))
        return result as String
    }
}
