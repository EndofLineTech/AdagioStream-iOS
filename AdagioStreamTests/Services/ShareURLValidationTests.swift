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

    // beads_mobilemusic-3ifs / 9pzn / g9a3: one check decides whether text may be a name, in the
    // extension's compose box and in the app.
    func testUsableNameDropsTextHoldingAnAddressPiece() {
        let url = URL(string: "http://alice:secret@example.com/live/alice/secret/1.ts?username=alice&password=secret")!
        for text in ["http://example.com", "see rtsp://x", "alice@example", "/live/alice/secret/1.ts",
                     "?username=alice&password=secret", "username=alice&password=secret", url.absoluteString] {
            XCTAssertNil(ShareURLValidation.usableName(text, url: url), text)
        }
    }

    func testUsableNameKeepsAPlainNameAndTrimsNewlines() {
        let url = URL(string: "http://example.com/live/1.ts")!
        XCTAssertEqual(ShareURLValidation.usableName("\n Kitchen Radio \n", url: url), "Kitchen Radio")
        XCTAssertNil(ShareURLValidation.usableName(" \n\t", url: url))
    }

    func testUsableNameIgnoresATrivialPath() {
        for address in ["http://example.com/", "http://example.com"] {
            XCTAssertEqual(ShareURLValidation.usableName("Radio / Talk", url: URL(string: address)!), "Radio / Talk", address)
        }
    }

    // Before the shared address has loaded, the compose box still drops anything address-shaped.
    func testUsableNameWithoutURLDropsAddressShapedText() {
        XCTAssertNil(ShareURLValidation.usableName("http://alice:secret@example.com/1.ts", url: nil))
        XCTAssertNil(ShareURLValidation.usableName("alice:secret@example.com", url: nil))
        XCTAssertEqual(ShareURLValidation.usableName("Kitchen Radio", url: nil), "Kitchen Radio")
    }

    func testPendingEntryDropsANameThatHoldsTheAddress() {
        let url = URL(string: "http://alice:secret@example.com/1.ts")!
        XCTAssertEqual(ShareURLValidation.pendingEntry(url: url, typedName: "Look: \(url.absoluteString)"),
                       ["url": url.absoluteString])
        XCTAssertEqual(ShareURLValidation.pendingEntry(url: url, typedName: "\nKitchen Radio\n"),
                       ["url": url.absoluteString, "name": "Kitchen Radio"])
    }
}
