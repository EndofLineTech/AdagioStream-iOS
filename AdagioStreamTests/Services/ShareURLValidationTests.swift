import XCTest
import UniformTypeIdentifiers
@testable import AdagioStream

/// beads_mobilemusic-uxb.6: ShareExtension can't be exercised directly from
/// AdagioStreamTests (separate target, Social/UIKit-dependent), so the pure
/// UTI-matching decision lives in ShareURLValidation and is covered here.
final class ShareURLValidationTests: XCTestCase {

    func testNoAttachmentsIsInvalid() {
        XCTAssertFalse(ShareURLValidation.hasURLAttachment(in: []))
    }

    func testURLAttachmentIsValid() {
        let provider = NSItemProvider(item: URL(string: "https://example.com")! as NSURL, typeIdentifier: UTType.url.identifier)
        XCTAssertTrue(ShareURLValidation.hasURLAttachment(in: [provider]))
    }

    func testPlainTextOnlyAttachmentIsInvalid() {
        let provider = NSItemProvider(item: "hello" as NSString, typeIdentifier: UTType.plainText.identifier)
        XCTAssertFalse(ShareURLValidation.hasURLAttachment(in: [provider]))
    }

    func testImageOnlyAttachmentIsInvalid() {
        let provider = NSItemProvider(item: Data() as NSData, typeIdentifier: UTType.image.identifier)
        XCTAssertFalse(ShareURLValidation.hasURLAttachment(in: [provider]))
    }

    func testURLAmongOtherAttachmentsIsValid() {
        let text = NSItemProvider(item: "hello" as NSString, typeIdentifier: UTType.plainText.identifier)
        let url = NSItemProvider(item: URL(string: "https://example.com")! as NSURL, typeIdentifier: UTType.url.identifier)
        XCTAssertTrue(ShareURLValidation.hasURLAttachment(in: [text, url]))
    }

    // beads_mobilemusic-lv2d: the extension queues a name only when one was typed; the app names the
    // rest by host (ProviderFormValidation.sharedEntryName), so the address never becomes the name.
    func testPendingEntryQueuesNoNameWhenNoneWasTyped() {
        let url = URL(string: "http://user:pass@example.com/live/user/pass/1.ts")!
        for typed in [nil, "", "  "] as [String?] {
            XCTAssertEqual(ShareURLValidation.pendingEntry(url: url, typedName: typed), ["url": url.absoluteString])
        }
    }

    func testPendingEntryKeepsTypedName() {
        let url = URL(string: "http://user:pass@example.com/1.ts")!
        XCTAssertEqual(ShareURLValidation.pendingEntry(url: url, typedName: " Kitchen Radio "),
                       ["url": url.absoluteString, "name": "Kitchen Radio"])
    }
}
