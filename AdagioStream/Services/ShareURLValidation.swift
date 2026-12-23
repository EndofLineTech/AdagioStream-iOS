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
