import XCTest
@testable import AdagioStream

/// Which Navidrome server error text may reach the screen or the log (beads_mobilemusic-1al0).
/// Same cases as Android `NavidromeServerTextTest` (PR #123).
final class NavidromeServerTextTests: XCTestCase {

    private func api(_ login: String = "listener", password: String = "sesame") -> NavidromeAPI {
        NavidromeAPI(host: URL(string: "https://music.example.test")!, username: login, password: password,
                     session: MockURLProtocolHandler.makeSession(), retryDelay: .zero)
    }

    private func shown(_ text: String, login: String = "listener", password: String = "sesame") -> String? {
        api(login, password: password).serverText(text)
    }

    func testAnEmptyLoginRejectsNothingOnItsOwn() {
        XCTAssertEqual(shown("Playlist not found", login: ""), "Playlist not found")
        XCTAssertEqual(shown("Playlist not found", login: "  "), "Playlist not found")
    }

    func testAShortLoginMatchesOnlyAsAWholeWord() {
        XCTAssertEqual(shown("Playlist not found", login: "a"), "Playlist not found")
        XCTAssertNil(shown("Not a playlist", login: "a"))
        XCTAssertEqual(shown("Administrator rights needed", login: "admin"), "Administrator rights needed")
        XCTAssertNil(shown("Playlist of Admin is locked", login: "admin"))
        XCTAssertNil(shown("Playlist of x.y is locked", login: "x.y"))
    }

    func testNavidromesStandardNotAuthorizedTextsAreShown() {
        XCTAssertEqual(shown("User not authorized for the given operation"), "User not authorized for the given operation")
        XCTAssertEqual(shown("User is not authorized for the given operation."), "User is not authorized for the given operation.")
    }

    func testAUserNamedByTheServerIsNeverShown() {
        XCTAssertNil(shown("User bob is not authorized"))
        XCTAssertNil(shown("user 'bob' not found"))
        XCTAssertNil(shown("Username carol is locked"))
    }

    func testTextHoldingThePasswordIsNeverShown() {
        XCTAssertNil(shown("bad token for sesame1", password: "sesame1"))
        XCTAssertNil(shown("bad token for SESAME1", password: "sesame1"))
    }

    func testAUserNameInFormEncodedTextIsNeverShown() {
        XCTAssertNil(shown("User+bob+is+not+authorized"))
        XCTAssertEqual(shown("User+not+authorized+for+the+given+operation"), "User+not+authorized+for+the+given+operation")
    }

    func testTextTheLogScrubberWouldChangeIsNeverShown() {
        XCTAssertNil(shown("Bearer abc123"))
        XCTAssertNil(shown(#"bad request {"token": "abc123"}"#))
    }

    func testALoginWithATrailingNewlineStillMatches() {
        XCTAssertNil(shown("Playlist of bob is locked", login: "bob\n"))
    }

    func testAddressesQueriesAndHiddenTextAreNeverShown() {
        for text in ["see https://music.example.test/rest/ping.view", "u=listener&t=abc&s=def", "fake:fake@host",
                     "bad %2F path", "host music.example.test down", "10.0.0.2 refused", "fe80::1 refused",
                     "port h:4533 closed", "token **** rejected", "token (hidden) rejected",
                     String(repeating: "x", count: 201), "   "] {
            XCTAssertNil(shown(text), text)
        }
        XCTAssertEqual(shown("  Playlist not found  "), "Playlist not found")
    }

    // MARK: - Through the API: the screen and the log only ever see filtered text

    private func failure(_ message: String, code: Int = 50, api: NavidromeAPI) async -> Error? {
        let body = #"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":\#(code),"message":"\#(message)"}}}"#
        MockURLProtocolHandler.responseQueue = [.init(json: body)]
        do { try await api.ping() } catch { return error }
        return nil
    }

    override func setUp() { super.setUp(); MockURLProtocolHandler.reset() }
    override func tearDown() { MockURLProtocolHandler.reset(); super.tearDown() }

    func testRejectedServerTextNeverLeavesTheAPI() async throws {
        let account = api("listener", password: "fakepass")
        for text in ["Playlist of listener is locked", "bad token for fakepass",
                     #"bad request http:\/\/h\/rest\/ping.view?u=listener&t=tok999&s=salt1"#] {
            let failed = await failure(text, api: account)
            let error = try XCTUnwrap(failed)
            XCTAssertEqual(error.localizedDescription, "Subsonic error 50.", text)
            XCTAssertEqual(NavidromeAPI.userMessage(for: error), "Subsonic error 50.", text)
            for logged in [error.redactedForLog, "\(error)", String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(logged.localizedCaseInsensitiveContains("listener"), logged)
                XCTAssertFalse(logged.contains("fakepass"), logged)
                XCTAssertFalse(logged.contains("tok999") || logged.contains("salt1"), logged)
            }
        }
    }

    func testSafeServerTextIsShownWithItsCode() async throws {
        let failed = await failure("Playlist not found", code: 70, api: api())
        let error = try XCTUnwrap(failed)
        XCTAssertEqual(NavidromeAPI.userMessage(for: error), "Subsonic error 70: Playlist not found")
        XCTAssertEqual(NavidromeAPI.editMessage(for: error, fallback: "Failed to create playlist."),
                       "Subsonic error 70: Playlist not found")
    }

    func testAnEditFallsBackToItsOwnCopyWhenServerTextIsRejected() async throws {
        let failed = await failure("Playlist of listener is locked", api: api())
        let error = try XCTUnwrap(failed)
        XCTAssertEqual(NavidromeAPI.editMessage(for: error, fallback: "Failed to remove track."), "Failed to remove track.")
    }

    func testOtherErrorsUseFixedCopy() {
        XCTAssertEqual(NavidromeAPI.editMessage(for: NavidromeAPI.APIError.timedOut, fallback: "Failed."),
                       NavidromeAPI.APIError.timedOut.errorDescription)
        let foreign = NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "u=listener&p=sesame"])
        XCTAssertEqual(NavidromeAPI.editMessage(for: foreign, fallback: "Failed to delete playlist."), "Failed to delete playlist.")
        XCTAssertEqual(NavidromeAPI.userMessage(for: foreign), "Unknown error")
        let decoding = NavidromeAPI.APIError.decodingError(foreign)
        XCTAssertEqual(decoding.errorDescription, "Data error: The server sent an unexpected response.")
    }
}
