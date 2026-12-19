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

    func testAudiobookshelfWrongKindOfServer() async {
        MockURLProtocolHandler.responseQueue = [.init(json: "<html>nginx</html>")]
        let text = await message { try await absTest() }
        XCTAssertEqual(text, "The server response was not in the expected format.")
    }

    // MARK: - AC5 / AC6: the saved sign-in is never touched

    private func seedSavedTokens(id: String) throws -> Data {
        let data = Data(#"{"accessToken":"SAVED","refreshToken":"SAVED"}"#.utf8)
        do { try KeychainService.save(data, for: "abs.tokens.\(id)") } catch {
            throw XCTSkip("Keychain unavailable in this test host: \(error)")
        }
        addTeardownBlock { KeychainService.delete(for: "abs.tokens.\(id)") }
        return data
    }

    func testSuccessUsesInMemoryClosuresAndLeavesSavedTokens() async throws {
        let id = UUID().uuidString
        let saved = try seedSavedTokens(id: id)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.loginOK), .init(json: Self.libraries)]
        try await absTest(providerID: id)
        XCTAssertEqual(spy.saves, 1, "the new token must go to the injected closure")
        XCTAssertEqual(KeychainService.load(for: "abs.tokens.\(id)"), saved)
    }

    func testFailureLeavesSavedTokens() async throws {
        let id = UUID().uuidString
        let saved = try seedSavedTokens(id: id)
        MockURLProtocolHandler.responseQueue = [.init(json: "{}", statusCode: 401)]
        _ = await message { try await absTest(providerID: id) }
        XCTAssertEqual(spy.saves, 0)
        XCTAssertEqual(KeychainService.load(for: "abs.tokens.\(id)"), saved)
    }

    func testCancelMidSignInWritesNothingAnywhere() async throws {
        let id = UUID().uuidString
        let saved = try seedSavedTokens(id: id)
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
        XCTAssertEqual(KeychainService.load(for: "abs.tokens.\(id)"), saved,
                       "cancel must leave the saved sign-in untouched")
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

    func testStartMovesThroughTestingToSuccess() async {
        let model = ConnectionTestModel()
        model.start { }
        XCTAssertEqual(model.state, .testing)
        await wait(model, for: .success)
    }

    func testDoubleTapRunsOneTest() async {
        let model = ConnectionTestModel()
        var runs = 0
        model.start { runs += 1 }
        model.start { runs += 1 }
        await wait(model, for: .success)
        XCTAssertEqual(runs, 1)
    }

    func testResetCancelsRunningTestAndLateResultNeverShows() async {
        let model = ConnectionTestModel()
        let gate = AsyncStream<Void>.makeStream()
        let finished = expectation(description: "stale work finished")
        // Ignores cancellation on purpose: the worst case for a stale result.
        model.start {
            for await _ in gate.stream {}
            finished.fulfill()
            throw URLError(.cannotConnectToHost)
        }
        model.reset()
        XCTAssertEqual(model.state, .idle)
        gate.continuation.finish()
        await fulfillment(of: [finished], timeout: 5)
        await Task.yield()
        XCTAssertEqual(model.state, .idle, "a late result from a cancelled test must not show")
    }

    func testOlderResultNeverOverwritesNewerTest() async {
        let model = ConnectionTestModel()
        let gate = AsyncStream<Void>.makeStream()
        let oldDone = expectation(description: "old finished")
        model.start {
            for await _ in gate.stream {}
            oldDone.fulfill()
            throw URLError(.cannotConnectToHost)
        }
        model.reset()
        model.start { }
        await wait(model, for: .success)
        gate.continuation.finish()
        await fulfillment(of: [oldDone], timeout: 5)
        await Task.yield()
        XCTAssertEqual(model.state, .success)
    }

    func testFailureCarriesMessageAndResetClearsIt() async {
        let model = ConnectionTestModel()
        model.start { throw NavidromeAPI.APIError.authenticationFailed }
        await wait(model, for: .failure("Authentication failed. Check your username and password."))
        model.reset()
        XCTAssertEqual(model.state, .idle)
    }
}
