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
        }
        let leaks = pieces.contains { piece in
            guard let piece, !piece.isEmpty else { return false }
            return name.range(of: piece, options: .caseInsensitive) != nil
        }
        return leaks ? nil : name
    }
}
