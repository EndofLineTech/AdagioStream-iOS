import Combine
import XCTest
@testable import AdagioStream

// Test Connection (parity-t68.11). Security contract under test: a test never
// touches the Keychain or the saved account, whether it succeeds, fails or is
// cancelled mid sign-in, and a late result from an old test never shows.

/// Never answers; reports when the request starts and when it is cancelled.
private final class HangingProtocol: URLProtocol {
    static var onStart: (() -> Void)?
    static var onStop: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.onStart?() }
    override func stopLoading() { Self.onStop?() }
}

/// Blocks until `open()`, and ignores cancellation (unlike AsyncStream, whose
/// iteration ends when its task is cancelled). Safe to open before anyone waits.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isOpen { lock.unlock(); c.resume() } else { waiter = c; lock.unlock() }
        }
    }
    func open() {
        lock.lock()
        isOpen = true
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume()
    }
}

/// Records every call the token closures receive.
private final class TokenSpy {
    private(set) var loads = 0, saves = 0, clears = 0
    var load: (String) -> AudiobookshelfAuth.Tokens? { { _ in self.loads += 1; return nil } }
    var save: (AudiobookshelfAuth.Tokens, String) -> Void { { _, _ in self.saves += 1 } }
    var clear: (String) -> Void { { _ in self.clears += 1 } }
}

@MainActor
final class ConnectionTesterTests: XCTestCase {

    private let host = URL(string: "https://srv.example.com")!
    private var session: URLSession!
    private let spy = TokenSpy()

    override func setUp() {
        super.setUp()
        MockURLProtocolHandler.reset()
        session = MockURLProtocolHandler.makeSession()
    }

    override func tearDown() {
        MockURLProtocolHandler.reset()
        HangingProtocol.onStart = nil
        HangingProtocol.onStop = nil
        super.tearDown()
    }

    private func absTest(
        providerID: String = UUID().uuidString, session: URLSession? = nil
    ) async throws {
        try await ConnectionTester.test(
            .audiobookshelf, host: host, username: "alice", password: "sesame",
            session: session ?? self.session, providerID: providerID,
            loadTokens: spy.load, saveTokens: spy.save, clearTokens: spy.clear
        )
    }

    private func message(_ work: () async throws -> Void) async -> String? {
        do { try await work(); return nil } catch { return ConnectionTester.message(for: error) }
    }

    private static let loginOK = #"{"user":{"accessToken":"A1"},"refreshToken":"R1"}"#
    private static let libraries = #"{"libraries":[{"id":"l1","name":"Books","mediaType":"book"}]}"#

    // MARK: - AC2: enabled only when every required field is filled

    func testCanTestTruthTable() {
        XCTAssertTrue(ConnectionTester.canTest(host: "https://h", username: "u", password: "p"))
        XCTAssertTrue(ConnectionTester.canTest(host: " http://h:4533 ", username: "u", password: "p"))
        XCTAssertFalse(ConnectionTester.canTest(host: "", username: "u", password: "p"))
        XCTAssertFalse(ConnectionTester.canTest(host: "   ", username: "u", password: "p"))
        XCTAssertFalse(ConnectionTester.canTest(host: "not a url", username: "u", password: "p"))
        XCTAssertFalse(ConnectionTester.canTest(host: "ftp://h", username: "u", password: "p"))
        XCTAssertFalse(ConnectionTester.canTest(host: "https://h", username: "", password: "p"))
        XCTAssertFalse(ConnectionTester.canTest(host: "https://h", username: "u", password: ""))
    }

    // MARK: - AC3: Navidrome

    func testNavidromeSuccess() async throws {
        MockURLProtocolHandler.responseQueue = [.init(json: #"{"subsonic-response":{"status":"ok","version":"1.16.1"}}"#)]
        try await ConnectionTester.test(.navidrome, host: host, username: "u", password: "p", session: session)
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.count, 1)
    }

    func testNavidromeWrongPasswordUsesSaveCopy() async {
        MockURLProtocolHandler.responseQueue = [.init(json: """
            {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":40,"message":"x"}}}
            """)]
        let text = await message {
            try await ConnectionTester.test(.navidrome, host: host, username: "u", password: "p", session: session)
        }
        XCTAssertEqual(text, "Authentication failed. Check your username and password.")
    }

    func testNavidromeUnreachable() async {
        MockURLProtocolHandler.stubbedError = URLError(.cannotConnectToHost)
        let text = await message {
            try await ConnectionTester.test(.navidrome, host: host, username: "u", password: "p", session: session)
        }
        XCTAssertTrue(text?.hasPrefix("Cannot reach the server") == true, text ?? "nil")
    }

    func testNavidromeWrongKindOfServer() async {
        MockURLProtocolHandler.responseQueue = [.init(json: "<html>nginx</html>")]
        let text = await message {
            try await ConnectionTester.test(.navidrome, host: host, username: "u", password: "p", session: session)
        }
        XCTAssertEqual(text, "The server did not return a Subsonic response. Verify the server URL.")
    }

    // MARK: - AC3: Audiobookshelf

    func testAudiobookshelfSuccessSignsInAndListsLibraries() async throws {
        MockURLProtocolHandler.responseQueue = [.init(json: Self.loginOK), .init(json: Self.libraries)]
        try await absTest()
        let paths = MockURLProtocolHandler.capturedRequests.compactMap { $0.url?.path }
        XCTAssertEqual(paths, ["/login", "/api/libraries"])
    }

    func testAudiobookshelfWrongPasswordUsesSaveCopy() async {
        MockURLProtocolHandler.responseQueue = [.init(json: "{}", statusCode: 401)]
        let text = await message { try await absTest() }
        XCTAssertEqual(text, "Login failed (HTTP 401). Check your username and password.")
    }

    func testAudiobookshelfUnreachable() async {
        MockURLProtocolHandler.stubbedError = URLError(.cannotConnectToHost)
        let text = await message { try await absTest() }
        XCTAssertTrue(text?.hasPrefix("Cannot reach the server") == true, text ?? "nil")
    }

    /// Apple's text for an untrusted certificate names the host: the fixed copy instead,
    /// Android's and Navidrome's (beads_mobilemusic-vvo9).
    func testAudiobookshelfUnreachableShowsFixedCopy() async {
        MockURLProtocolHandler.stubbedError = URLError(.serverCertificateUntrusted, userInfo: [
            NSLocalizedDescriptionKey: "The certificate for this server is invalid. You might be connecting to a server that is pretending to be “abs.example.com”."])
        let text = await message { try await absTest() }
        XCTAssertEqual(text, "Cannot reach the server. Check your network and server address.")
    }

    func testAudiobookshelfWrongKindOfServer() async {
        MockURLProtocolHandler.responseQueue = [.init(json: "<html>nginx</html>")]
        let text = await message { try await absTest() }
        XCTAssertEqual(text, "The server response was not in the expected format.")
    }

    // MARK: - Ephemeral session: nothing persists after an abandoned test

    func testDefaultSessionIsEphemeralWithSameTimeoutsAsBefore() {
        let config = ConnectionTester.makeSession().configuration
        XCTAssertEqual(config.timeoutIntervalForRequest, 15)
        XCTAssertEqual(config.timeoutIntervalForResource, 30)
        XCTAssertNil(config.urlCache, "a ping URL holds a salted token: it must not be cached")
    }

    // MARK: - AC5 / AC6: the saved sign-in is never touched
    //
    // The in-memory-closure checks need no Keychain, so they run under CI's
    // CODE_SIGNING_ALLOWED=NO. Only the extra "saved item is unchanged" check
    // needs a Keychain, and it is skipped where there isn't one.

    private func seedSavedTokens(id: String) -> Data? {
        let data = Data(#"{"accessToken":"SAVED","refreshToken":"SAVED"}"#.utf8)
        guard (try? KeychainService.save(data, for: "abs.tokens.\(id)")) != nil else { return nil }
        addTeardownBlock { KeychainService.delete(for: "abs.tokens.\(id)") }
        return data
    }

    private func assertKeychainUntouched(_ id: String, _ saved: Data?, file: StaticString = #filePath, line: UInt = #line) {
        if let saved {
            XCTAssertEqual(KeychainService.load(for: "abs.tokens.\(id)"), saved, file: file, line: line)
        } else {
            XCTAssertNil(KeychainService.load(for: "abs.tokens.\(id)"), file: file, line: line)
        }
    }

    func testSuccessUsesInMemoryClosuresAndLeavesSavedTokens() async throws {
        let id = UUID().uuidString
        let saved = seedSavedTokens(id: id)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.loginOK), .init(json: Self.libraries)]
        try await absTest(providerID: id)
        XCTAssertEqual(spy.saves, 1, "the new token must go to the injected closure")
        XCTAssertEqual(spy.clears, 0)
        assertKeychainUntouched(id, saved)
    }

    func testFailureLeavesSavedTokens() async {
        let id = UUID().uuidString
        let saved = seedSavedTokens(id: id)
        MockURLProtocolHandler.responseQueue = [.init(json: "{}", statusCode: 401)]
        _ = await message { try await absTest(providerID: id) }
        XCTAssertEqual(spy.saves, 0)
        assertKeychainUntouched(id, saved)
    }

    func testCancelMidSignInWritesNothingAnywhere() async {
        let id = UUID().uuidString
        let saved = seedSavedTokens(id: id)
        let hang = URLSessionConfiguration.ephemeral
        hang.protocolClasses = [HangingProtocol.self]
        let started = expectation(description: "login request started")
        HangingProtocol.onStart = { started.fulfill() }

        let task = Task { try await self.absTest(providerID: id, session: URLSession(configuration: hang)) }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        let result = await task.result

        XCTAssertThrowsError(try result.get(), "a cancelled test must not report success")
        XCTAssertEqual(spy.saves, 0)
        XCTAssertEqual(spy.clears, 0)
        assertKeychainUntouched(id, saved)
    }

    func testDefaultClosuresNeverWriteTheKeychain() async throws {
        let id = UUID().uuidString
        MockURLProtocolHandler.responseQueue = [.init(json: Self.loginOK), .init(json: Self.libraries)]
        try await ConnectionTester.test(
            .audiobookshelf, host: host, username: "u", password: "p", session: session, providerID: id)
        XCTAssertNil(KeychainService.load(for: "abs.tokens.\(id)"))
    }

    // MARK: - AC4: model state, cancel on change, late results

    private func wait(_ model: ConnectionTestModel, for state: ConnectionTestModel.State) async {
        let done = expectation(description: "state \(state)")
        let sub = model.$state.sink { if $0 == state { done.fulfill() } }
        await fulfillment(of: [done], timeout: 5)
        sub.cancel()
    }

    /// Lets a finished background task run its tail on the main actor.
    private func settle() async { try? await Task.sleep(nanoseconds: 150_000_000) }

    func testStartMovesThroughTestingToSuccess() async {
        let model = ConnectionTestModel()
        model.start { }
        XCTAssertEqual(model.state, .testing)
        await wait(model, for: .success)
    }

    /// Removing the `guard !isTesting` in start() runs the work twice.
    func testDoubleTapRunsOneTest() async {
        let model = ConnectionTestModel()
        let gate = Gate()
        var runs = 0
        model.start { runs += 1; await gate.wait() }
        model.start { runs += 1 }
        gate.open()
        await wait(model, for: .success)
        XCTAssertEqual(runs, 1)
    }

    /// Removing `task?.cancel()` in reset() leaves the work running.
    func testResetCancelsTheRunningWork() async {
        let model = ConnectionTestModel()
        let cancelled = expectation(description: "work saw cancellation")
        model.start {
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { cancelled.fulfill() }
        }
        model.reset()
        XCTAssertEqual(model.state, .idle)
        await fulfillment(of: [cancelled], timeout: 5)
    }

    /// The work ignores cancellation and finishes after reset(). Removing the
    /// generation guard in start() lets its failure show.
    func testResetThenLateResultNeverShows() async {
        let model = ConnectionTestModel()
        let gate = Gate()
        let finished = expectation(description: "stale work finished")
        model.start {
            await gate.wait()
            finished.fulfill()
            throw URLError(.cannotConnectToHost)
        }
        model.reset()
        XCTAssertEqual(model.state, .idle)
        gate.open()
        await fulfillment(of: [finished], timeout: 5)
        await settle()
        XCTAssertEqual(model.state, .idle, "a late result from a cancelled test must not show")
    }

    /// Old work (ignores cancellation) finishes after a newer test succeeded.
    /// Removing the generation guard lets the old failure overwrite `.success`.
    func testOlderResultNeverOverwritesNewerTest() async {
        let model = ConnectionTestModel()
        let gate = Gate()
        let oldDone = expectation(description: "old finished")
        model.start {
            await gate.wait()
            oldDone.fulfill()
            throw URLError(.cannotConnectToHost)
        }
        model.reset()
        model.start { }
        await wait(model, for: .success)
        gate.open()
        await fulfillment(of: [oldDone], timeout: 5)
        await settle()
        XCTAssertEqual(model.state, .success)
    }

    func testFailureCarriesMessageAndResetClearsIt() async {
        let model = ConnectionTestModel()
        model.start { throw NavidromeAPI.APIError.authenticationFailed }
        await wait(model, for: .failure("Authentication failed. Check your username and password."))
        model.reset()
        XCTAssertEqual(model.state, .idle)
    }

    /// A form-level reset (form disappears, field edited off screen) while a
    /// result is showing returns to idle.
    func testResetClearsAShownSuccess() async {
        let model = ConnectionTestModel()
        model.start { }
        await wait(model, for: .success)
        model.reset()
        XCTAssertEqual(model.state, .idle)
    }
}
