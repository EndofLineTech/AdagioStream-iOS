import Foundation
import UniformTypeIdentifiers

/// Pure, testable check for whether a share-sheet's attachments include a
/// URL (beads_mobilemusic-uxb.6). ShareViewController uses this to gate the
/// Post button (isContentValid()) and to distinguish "saved" from "nothing
/// found" in didSelectPost() before completing the request.
///
/// Kept out of ShareViewController.swift (which depends on Social/UIKit,
/// unavailable to the AdagioStreamTests target) so it's unit-testable; this
/// file is compiled into both the AdagioStream app target and the
/// ShareExtension target via project.yml's shared-file sources (mirrors how
/// Constants.swift is already shared between the two).
enum ShareURLValidation {
    static func hasURLAttachment(in attachments: [NSItemProvider]) -> Bool {
        attachments.contains { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }
    }

    /// The queue entry for a shared address. A name goes in only when the user typed a usable one: the app
    /// names the rest (`ProviderFormValidation.sharedEntryName`), as the address can hold a login (lv2d).
    static func pendingEntry(url: URL, typedName: String?) -> [String: String] {
        guard let name = usableName(typedName, url: url) else { return ["url": url.absoluteString] }
        return ["url": url.absoluteString, "name": name]
    }

    /// The narrow check for a saved name (j43s): true when it holds, ignoring case, the entry's whole address,
    /// its password (raw or decoded, from 4 characters) or its `user:password` / `user@host` login. A user name alone, an `@`, the
    /// path and the query don't count: renaming is permanent, so a name the user chose must survive.
    static func nameHoldsLogin(_ name: String, url: URL) -> Bool {
        var pieces = [url.absoluteString]
        for encoded in [false, true] {
            let user = url.user(percentEncoded: encoded) ?? "", password = url.password(percentEncoded: encoded) ?? ""
            // ponytail: a short password ("1") alone would rename "BBC 1"; under 4 characters only the forms below count.
            if password.count >= 4 { pieces.append(password) }
            if !user.isEmpty, !password.isEmpty { pieces.append("\(user):\(password)") }
            if !user.isEmpty, let host = url.host(percentEncoded: encoded), !host.isEmpty { pieces.append("\(user)@\(host)") }
        }
        for login in logins(url.absoluteString) {
            for (user, password) in [(login.user, login.password), (decoded(login.user), decoded(login.password))] {
                if password.count >= 4 { pieces.append(password) }
                if !user.isEmpty, !password.isEmpty { pieces.append("\(user):\(password)") }
                if !user.isEmpty, !login.host.isEmpty { pieces.append("\(user)@\(login.host)") }
            }
        }
        return pieces.contains { !$0.isEmpty && name.range(of: $0, options: .caseInsensitive) != nil }
    }

    /// The one check for text that would name a shared stream (lv2d, 3ifs, 9pzn): trimmed, or nil when empty
    /// or when it could hold a login: an address shape (`://`, `@`), the address, its user name or password,
    /// or its path (other than `/`) or query. Without the URL (not loaded yet), only the address shape counts.
    /// ponytail: a very short user name or path (`a`) sends most typed names to the host; safe side of the trade.
    static func usableName(_ text: String?, url: URL?) -> String? {
        let name = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return nil }
        var pieces: [String?] = ["://", "@"]
        if let url {
            pieces += [url.absoluteString,
                       url.user(percentEncoded: false), url.user(percentEncoded: true),
                       url.password(percentEncoded: false), url.password(percentEncoded: true),
                       url.query(percentEncoded: false), url.query(percentEncoded: true)]
            pieces += [url.path(percentEncoded: false), url.path(percentEncoded: true)].map { $0 == "/" ? nil : $0 }
            pieces += logins(url.absoluteString).flatMap { [$0.user, $0.password, decoded($0.user), decoded($0.password)] }
        }
        let leaks = pieces.contains { piece in
            guard let piece, !piece.isEmpty else { return false }
            return name.range(of: piece, options: .caseInsensitive) != nil
        }
        return leaks ? nil : name
    }

    /// Each login `address` may hold, whatever Foundation reads as its host (x1mr: it reads `http://bob:12/ss@h/x`
    /// as host `bob`, port 12). As Android's `CustomPlaylistManager.logins` (PR #136): the login a URL parser reads,
    /// up to the last `@` before the first `/ ? #`; and, for a raw `/ ? # @` in the password, a user name without
    /// `/ ? # @ [` then up to each later `@`, unless the password is a port and path (`h:8080/x?m=a@b.c`) and no
    /// host and `/ ? # :` (or, with no `?` before the `@`, the end) follow that `@`. The host runs from the `@` to the next `/ ? #`. A loose password and host
    /// are at most 256 characters (each copy, the parsed login's too), so any address, of any length or number of `@`, gives at most 257 short ones.
    /// ponytail: `bob:12?ss@h.example` with nothing after the host reads as a port, so its login is missed; as in logs.
    static func logins(_ address: String) -> [(user: String, password: String, host: String)] {
        guard let scheme = address.range(of: "://") else { return [] }
        let rest = Array(address[scheme.upperBound...].unicodeScalars)
        let ends: Set<Unicode.Scalar> = ["/", "?", "#"]
        func text(_ range: Range<Int>) -> String { String(String.UnicodeScalarView(rest[range])) }
        func login(_ at: Int) -> (user: String, password: String, host: String) {
            let colon = rest[..<at].firstIndex(of: ":")
            let host = rest[(at + 1)...].prefix(maxLoose).prefix { !ends.contains($0) }
            // At most maxLoose characters each, also for the parsed login (a prefix matches more: the safe side).
            return (text(0..<min(colon ?? at, maxLoose)), colon.map { text(($0 + 1)..<min(at, $0 + 1 + maxLoose)) } ?? "",
                    text(host.startIndex..<host.endIndex))
        }
        let authority = rest.firstIndex { ends.contains($0) } ?? rest.count
        var found = rest[..<authority].lastIndex(of: "@").map { [$0] } ?? []
        if let colon = rest.firstIndex(of: ":"), (1...maxLoose).contains(colon),
           !rest[..<colon].contains(where: { "/?#@[".unicodeScalars.contains($0) }), colon + 1 < rest.count {
            for at in (colon + 1)...min(colon + 1 + maxLoose, rest.count - 1) where rest[at] == "@" && !found.contains(at) {
                let password = rest[(colon + 1)..<at]
                if !isPortAndPath(password) || isHostAndDelimiter(rest[(at + 1)...].prefix(maxLoose + 1), endsToo: !password.contains("?")) {
                    found.append(at)
                }
            }
        }
        return found.map(login)
    }

    private static let maxLoose = 256

    /// `\d{1,5}[/?].*`
    private static func isPortAndPath(_ text: ArraySlice<Unicode.Scalar>) -> Bool {
        let digits = text.prefix { ("0"..."9").contains($0) }.count
        return (1...5).contains(digits) && digits < text.count && "/?".unicodeScalars.contains(text[text.startIndex + digits])
    }

    /// `[\w.%-]{1,256}[/?#:]` at the start (`%`: URL encodes a non-ASCII host or `[ ]` after a raw `/`), or with `endsToo` the whole text. Android has no `endsToo`, so it misses
    /// `bob:12/ss@h.example`; the `?` rule keeps `h:8080/x?e=a@b.c` (an `@` in the query) an ordinary address.
    private static func isHostAndDelimiter(_ text: ArraySlice<Unicode.Scalar>, endsToo: Bool) -> Bool {
        let host = text.prefix { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || "_.-%".unicodeScalars.contains($0)) }.count
        guard (1...maxLoose).contains(host) else { return false }
        return host < text.count ? "/?#:".unicodeScalars.contains(text[text.startIndex + host]) : endsToo
    }

    private static func decoded(_ text: String) -> String { text.removingPercentEncoding ?? text }
}
