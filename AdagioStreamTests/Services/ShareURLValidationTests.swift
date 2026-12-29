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

    // MARK: - beads_mobilemusic-x1mr: Foundation reads http://bob:12/ss@h.example/x as host "bob", port 12

    private let misread = URL(string: "http://bob:12/ss@h.example/x")!

    func testUsableNameDropsTheLoginFoundationReadsAsHostAndPort() {
        for typed in ["bob", "Bob's radio", "12/ss", "Radio 12/ss", "bob:12/ss"] {
            XCTAssertNil(ShareURLValidation.usableName(typed, url: misread), typed)
            XCTAssertNil(ShareURLValidation.pendingEntry(url: misread, typedName: typed)["name"], typed)
        }
        XCTAssertEqual(ShareURLValidation.usableName("Kitchen Radio", url: misread), "Kitchen Radio")
    }

    private func logins(_ address: String) -> [String] {
        ShareURLValidation.logins(address).map { "\($0.user):\($0.password)@\($0.host)" }
    }

    func testLoginsReadsEachLaterAtAsACandidate() {
        XCTAssertEqual(logins(misread.absoluteString), ["bob:12/ss@h.example"])
        XCTAssertEqual(logins("http://a:b@c@h.example/x"), ["a:b@c@h.example", "a:b@c@h.example"])
        // A port and path count only when a host and / ? # : follow the @ (as Android's UrlSanitizer).
        XCTAssertEqual(logins("http://example.com:8080/x?e=a@b.c"), [])
        XCTAssertEqual(logins("http://bob:12/ss@h.example"), ["bob:12/ss@h.example"], "nothing after the host")
    }

    /// Ordinary addresses give only the login a URL parser reads, so they behave as before.
    func testLoginsOfOrdinaryAddressesIsTheParsedLoginAlone() {
        let cases: [(String, [String])] = [
            ("http://example.com/live/1.ts", []),
            ("http://alice:secret@example.com/1.ts", ["alice:secret@example.com"]),
            ("http://alice@example.com/1.ts", ["alice:@example.com"]),
            ("http://example.com/x?u=alice@example.org", []),
            ("http://[2001:db8::1]:8080/x", []),
            ("http://example.com:8080/live/alice/secret/1.ts", []),
            ("http://alice:secret@example.com:8080/live/alice/secret/1.ts", ["alice:secret@example.com:8080"]),
        ]
        for (address, want) in cases { XCTAssertEqual(logins(address), want, address) }
    }

    /// After a raw `/` in the password URL percent-encodes a non-ASCII host and IPv6 brackets (PR #72 review).
    func testAPercentEncodedHostAfterTheLoginStillCounts() throws {
        for address in ["http://bob:12/ss@münchen.de/x", "http://bob:12/ss@[2001:db8::1]/x", "http://bob:12/ss@h%2Dx.example/x"] {
            let url = try XCTUnwrap(URL(string: address), address)
            for typed in ["bob", "12/ss"] { XCTAssertNil(ShareURLValidation.usableName(typed, url: url), "\(typed) \(address)") }
            for name in ["Radio bob:12/ss", "Radio 12/ss"] {
                XCTAssertTrue(ShareURLValidation.nameHoldsLogin(name, url: url), "\(name) \(address)")
            }
            XCTAssertEqual(ShareURLValidation.usableName("Kitchen Radio", url: url), "Kitchen Radio", address)
            XCTAssertFalse(ShareURLValidation.nameHoldsLogin("Kitchen Radio", url: url), address)
        }
    }

    /// 8 KB of `@` after a colon: at most 256 short candidates, so this stays linear (Android PR #136).
    func testAHostileAddressStaysFastAndSmall() throws {
        let url = try XCTUnwrap(URL(string: "http://bob:12/" + String(repeating: "@x/", count: 2_700)))
        let start = Date()
        let logins = ShareURLValidation.logins(url.absoluteString)
        XCTAssertLessThanOrEqual(logins.count, 258)
        XCTAssertTrue(logins.allSatisfy { $0.user.count + $0.password.count + $0.host.count <= 600 })
        for _ in 0..<20 {
            _ = ShareURLValidation.usableName("Kitchen Radio", url: url)
            _ = ShareURLValidation.nameHoldsLogin("Kitchen Radio", url: url)
            _ = ProviderFormValidation.sharedEntryName(typed: nil, url: url)
        }
        // 1 MB with no `/`: the parsed login spans it all, and is copied at most 256 characters a part.
        let huge = "http://bob:12" + String(repeating: "@x", count: 500_000)
        let hugeLogins = ShareURLValidation.logins(huge)
        XCTAssertLessThanOrEqual(hugeLogins.count, 258)
        XCTAssertTrue(hugeLogins.allSatisfy { $0.user.count + $0.password.count + $0.host.count <= 800 })
        if let hugeURL = URL(string: huge) {
            _ = ShareURLValidation.usableName("Kitchen Radio", url: hugeURL)
            _ = ShareURLValidation.nameHoldsLogin("Kitchen Radio", url: hugeURL)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    // MARK: - beads_mobilemusic-ndfg: several links, no link, and the words around one link (parity-2gs, Android 4uvu)

    func testLinksFindsEachStreamLinkOnce() {
        let url = URL(string: "http://example.com/live/1.ts")!
        XCTAssertEqual(ShareURLValidation.links(text: "Jazz http://a.example/1.ts and rtsp://b.example/2", urls: []).count, 2)
        XCTAssertEqual(ShareURLValidation.links(text: "Jazz \(url.absoluteString)", urls: [url]), [url.absoluteString])
        XCTAssertEqual(ShareURLValidation.links(text: "Jazz \(url.absoluteString)/", urls: [url]).count, 1, "a trailing / is the same link")
        XCTAssertEqual(ShareURLValidation.links(text: "Jazz", urls: [url, URL(string: "http://other.example/2.ts")!]).count, 2)
        XCTAssertEqual(ShareURLValidation.links(text: "Jazz ftp://x.example/a mailto:a@b.c", urls: [url]).count, 1, "only stream schemes")
        for text in [nil, "", "  ", "Just words"] as [String?] {
            XCTAssertEqual(ShareURLValidation.links(text: text, urls: []), [], text ?? "nil")
        }
    }

    func testSharedNameIsTheWordsAroundTheLink() {
        let url = URL(string: "http://example.com/live/1.ts")!
        XCTAssertEqual(ShareURLValidation.sharedName("Kitchen  Radio\n\(url.absoluteString) now", url: url), "Kitchen Radio now")
        XCTAssertEqual(ShareURLValidation.sharedName("Kitchen Radio", url: url), "Kitchen Radio")
        for text in [nil, "", " ", url.absoluteString] as [String?] {
            XCTAssertNil(ShareURLValidation.sharedName(text, url: url), text ?? "nil")
        }
    }

    /// Android's sharedStreamName: words holding any 4+ character piece of the link (whole, case as typed) count as none.
    func testSharedNameDropsWordsHoldingAPieceOfTheLink() {
        let xtream = URL(string: "http://tv.example.com:8080/live/alice/hunter22/1234.ts")!
        let query = URL(string: "http://tv.example.com/get.php?username=alice&password=hunter22&type=m3u")!
        let login = URL(string: "http://alice:hunter22@tv.example.com/1.ts")!
        for url in [xtream, query, login] {
            for words in ["alice radio", "Radio hunter22", "tv.example.com radio", "(hunter22)"] {
                XCTAssertNil(ShareURLValidation.sharedName("\(words) \(url.absoluteString)", url: url), "\(words) \(url)")
            }
            XCTAssertEqual(ShareURLValidation.sharedName("Kitchen Radio \(url.absoluteString)", url: url), "Kitchen Radio")
        }
        // ponytail on Android too: `live` from an Xtream path sends `live jazz` to the host.
        XCTAssertNil(ShareURLValidation.sharedName("live jazz", url: xtream))
        // A decoded password counts too.
        let encoded = URL(string: "http://alice:p%40ss%20word@tv.example.com/1.ts")!
        XCTAssertNil(ShareURLValidation.sharedName("Radio p@ss word", url: encoded))
    }

    func testSharedNameHidesAnyOtherLoginInTheWords() throws {
        let url = URL(string: "http://example.com/1.ts")!
        let name = try XCTUnwrap(ShareURLValidation.sharedName("Radio password=zz9secret \(url.absoluteString)", url: url))
        XCTAssertFalse(name.contains("zz9secret"), name)
    }

    /// PR #126 review: a text link that is the attachment counts once, around punctuation, case or percent-encoding.
    func testATextLinkThatIsTheAttachmentCountsOnce() {
        let url = URL(string: "http://h.example/live.m3u8")!
        for text in ["Jazz FM (http://h.example/live.m3u8)", "Jazz FM HTTP://H.EXAMPLE/live.m3u8.", "Jazz FM \"http://h.example/live.m3u8\","] {
            XCTAssertEqual(ShareURLValidation.links(text: text, urls: [url]).count, 1, text)
            XCTAssertEqual(ShareURLValidation.sharedName(text, url: url), "Jazz FM", text)
        }
        let encoded = URL(string: "http://h.example/caf%C3%A9.m3u8")!
        XCTAssertEqual(ShareURLValidation.links(text: "Jazz http://h.example/café.m3u8", urls: [encoded]).count, 1)
        // A different path is still another link.
        XCTAssertEqual(ShareURLValidation.links(text: "Jazz (http://h.example/other.m3u8)", urls: [url]).count, 2)
    }

    /// As Android's MAX_STREAM_NAME_LENGTH.
    func testSharedNameIsAtMost200Characters() throws {
        let url = URL(string: "http://example.com/1.ts")!
        let long = Array(repeating: "Jazz", count: 100).joined(separator: " ")
        XCTAssertEqual(try XCTUnwrap(ShareURLValidation.sharedName("\(long) \(url.absoluteString)", url: url)).count, 200)
    }

    /// 9pfm, as Android's sharedStreamUrl: a text-only share with one link, words around it, takes that link.
    func testTextLinkTakesTheOneLinkInPlainText() {
        XCTAssertEqual(ShareURLValidation.textLink("Listen to Jazz FM http://h.example/live.m3u8 now"),
                       URL(string: "http://h.example/live.m3u8"))
        XCTAssertEqual(ShareURLValidation.textLink("(https://h.example/a.mp3)."), URL(string: "https://h.example/a.mp3"))
    }

    /// The same link twice is one link.
    func testTextLinkCountsTheSameLinkOnce() {
        XCTAssertEqual(ShareURLValidation.textLink("http://h.example/a.ts again http://h.example/a.ts"),
                       URL(string: "http://h.example/a.ts"))
    }

    /// The words around the link name it; the login never does.
    func testTextLinkNameDropsTheLogin() throws {
        let text = "Jazz http://bob:hunter22@h/x.ts"
        let url = try XCTUnwrap(ShareURLValidation.textLink(text))
        let name = ShareURLValidation.sharedName(text, url: url)
        XCTAssertEqual(name, "Jazz")
        XCTAssertFalse(name?.contains("hunter22") ?? false)
    }

    /// Several links or none: no link (the several-links alert or the no-link hint shows instead).
    func testTextLinkIsNilForSeveralLinksOrNone() {
        XCTAssertNil(ShareURLValidation.textLink("http://a.example/1.ts and http://b.example/2.ts"))
        XCTAssertNil(ShareURLValidation.textLink("no link here"))
        XCTAssertNil(ShareURLValidation.textLink("ftp://h.example/a.mp3"))
        XCTAssertNil(ShareURLValidation.textLink(nil))
        // As Android's MAX_SHARED_URL_LENGTH.
        XCTAssertNil(ShareURLValidation.textLink("http://h.example/" + String(repeating: "a", count: 8192)))
    }
}
