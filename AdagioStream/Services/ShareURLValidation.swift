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

    /// The queue entry for a shared address. A name goes in only when the user typed one: the app names the
    /// rest (`ProviderFormValidation.sharedEntryName`), as the address can hold a login (beads_mobilemusic-lv2d).
    static func pendingEntry(url: URL, typedName: String?) -> [String: String] {
        let name = typedName?.trimmingCharacters(in: .whitespaces) ?? ""
        return name.isEmpty ? ["url": url.absoluteString] : ["url": url.absoluteString, "name": name]
    }
}
