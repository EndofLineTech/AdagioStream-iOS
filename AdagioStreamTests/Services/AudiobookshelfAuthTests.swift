import Security
import XCTest
@testable import AdagioStream

// Covers the subtle auth logic: refresh rotates + persists the new refresh
// token, and a 401 triggers exactly one refresh-then-retry.

final class AudiobookshelfAuthTests: XCTestCase {

    private var session: URLSession!
    /// In-memory token store shared with the actor via injection.
    private var stored: [String: AudiobookshelfAuth.Tokens] = [:]

    override func setUp() {
        super.setUp()
        MockURLProtocolHandler.reset()
        session = MockURLProtocolHandler.makeSession()
        stored = [:]
    }

    override func tearDown() {
        MockURLProtocolHandler.reset()
        super.tearDown()
    }

    private func makeAuth(seed: AudiobookshelfAuth.Tokens? = nil,
                          host: String = "https://abs.example.com",
                          username: String = "alice", password: String = "sesame") -> AudiobookshelfAuth {
        if let seed { stored["k"] = seed }
        return AudiobookshelfAuth(
            host: URL(string: host)!,
            username: username,
            password: password,
            providerID: "PID",
            session: session,
            loadTokens: { _ in self.stored["k"] },
            saveTokens: { t, _ in self.stored["k"] = t },
            clearTokens: { _ in self.stored["k"] = nil }
        )
    }

    // MARK: - login persists tokens + captures permissions

    func testLoginParsesTokensAndPermissions() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: """
                {"user":{"accessToken":"A1","permissions":{"download":true},
                 "mediaProgress":[{"currentTime":10.0,"progress":0.5,"isFinished":false}]},
                 "refreshToken":"R1"}
                """)
        ]
        let auth = makeAuth()
        let sessionResult = try await auth.login()

        XCTAssertEqual(sessionResult.tokens.accessToken, "A1")
        XCTAssertEqual(sessionResult.tokens.refreshToken, "R1")
        XCTAssertTrue(sessionResult.canDownload)
        XCTAssertEqual(stored["k"]?.refreshToken, "R1", "tokens must persist to the store")
    }

    // MARK: - ymf.1: login/refresh preserve a reverse-proxy subpath in the host

    func testLoginHitsSubpath() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: #"{"user":{"accessToken":"A1"},"refreshToken":"R1"}"#)
        ]
        let auth = makeAuth(host: "https://h/audiobookshelf")
        _ = try await auth.login()

        let url = MockURLProtocolHandler.capturedRequests.last?.url
        XCTAssertEqual(url?.absoluteString, "https://h/audiobookshelf/login",
                       "login must preserve the subpath, not resolve to https://h/login")
    }

    func testRefreshHitsSubpath() async throws {
        let auth = makeAuth(seed: .init(accessToken: "A1", refreshToken: "R1"),
                            host: "https://h/audiobookshelf")
        MockURLProtocolHandler.responseQueue = [
            .init(json: #"{"user":{"accessToken":"A2"},"refreshToken":"R2"}"#)
        ]
        try await auth.refresh()

        let url = MockURLProtocolHandler.capturedRequests.last?.url
        XCTAssertEqual(url?.absoluteString, "https://h/audiobookshelf/auth/refresh",
                       "refresh must preserve the subpath, not resolve to https://h/auth/refresh")
    }

    // MARK: - refresh rotates and persists the new refresh token

    func testRefreshRotatesRefreshToken() async throws {
        let auth = makeAuth(seed: .init(accessToken: "A1", refreshToken: "R1"))
        MockURLProtocolHandler.responseQueue = [
            .init(json: #"{"user":{"accessToken":"A2"},"refreshToken":"R2"}"#)
        ]

        try await auth.refresh()

        XCTAssertEqual(stored["k"]?.accessToken, "A2")
        XCTAssertEqual(stored["k"]?.refreshToken, "R2", "refresh token must rotate to the new value")

        // The refresh request must carry the OLD refresh token in the header.
        let sentHeader = MockURLProtocolHandler.capturedRequests.last?
            .value(forHTTPHeaderField: "x-refresh-token")
        XCTAssertEqual(sentHeader, "R1")
    }

    // MARK: - refresh failure forces re-login (tokens cleared)

    func testRefreshFailureClearsTokens() async {
        let auth = makeAuth(seed: .init(accessToken: "A1", refreshToken: "R1"))
        MockURLProtocolHandler.responseQueue = [.init(json: "{}", statusCode: 401)]

        do {
            try await auth.refresh()
            XCTFail("Expected reauthRequired")
        } catch AudiobookshelfAuth.AuthError.reauthRequired {
            XCTAssertNil(stored["k"], "a failed refresh must clear the token pair")
        } catch {
            XCTFail("Expected reauthRequired, got \(error)")
        }
    }

    // MARK: - OIDC provider with lost tokens must demand re-auth, not empty login

    func testEmptyPasswordLoginThrowsReauthWithoutNetworkCall() async {
        // OIDC provider (empty creds), tokens lost from the Keychain.
        let auth = AudiobookshelfAuth(
            host: URL(string: "https://abs.example.com")!,
            username: "", password: "",
            providerID: "PID",
            session: session,
            loadTokens: { _ in nil },
            saveTokens: { _, _ in },
            clearTokens: { _ in }
        )
        do {
            _ = try await auth.login()
            XCTFail("Expected reauthRequired")
        } catch AudiobookshelfAuth.AuthError.reauthRequired {
            // Must NOT have POSTed empty creds to /login.
            XCTAssertTrue(MockURLProtocolHandler.capturedRequests.isEmpty,
                          "empty-password login must not hit the network")
        } catch {
            XCTFail("Expected reauthRequired, got \(error)")
        }
    }

    func testAuthorizedRequestWithLostOIDCTokensThrowsReauth() async {
        // authorizedData with no tokens falls into login(); for an OIDC provider
        // that must surface reauthRequired, not a 401 "check your password".
        let auth = AudiobookshelfAuth(
            host: URL(string: "https://abs.example.com")!,
            username: "", password: "",
            providerID: "PID",
            session: session,
            loadTokens: { _ in nil },
            saveTokens: { _, _ in },
            clearTokens: { _ in }
        )
        var req = URLRequest(url: URL(string: "https://abs.example.com/api/me")!)
        req.httpMethod = "GET"
        do {
            _ = try await auth.authorizedData(for: req)
            XCTFail("Expected reauthRequired")
        } catch AudiobookshelfAuth.AuthError.reauthRequired {
            // ok
        } catch {
            XCTFail("Expected reauthRequired, got \(error)")
        }
    }

    /// beads_mobilemusic-9per: a device without tokens (they no longer sync) signs in on its own.
    func testAPasswordAccountWithoutTokensSignsInOnItsOwn() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: #"{"user":{"accessToken":"A1"},"refreshToken":"R1"}"#),
            .init(json: "{}"),
        ]
        let auth = makeAuth()
        let (_, http) = try await auth.authorizedData(for: URLRequest(url: URL(string: "https://abs.example.com/api/me")!))
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(stored["k"]?.refreshToken, "R1")
    }

    /// beads_mobilemusic-9per: the tokens are saved on this device only, never to iCloud Keychain.
    func testTokensAreStoredOnThisDeviceOnly() async throws {
        let id = "9per-\(UUID().uuidString)"
        let auth = AudiobookshelfAuth(host: URL(string: "https://abs.example.com")!, username: "alice",
                                      password: "sesame", providerID: id, session: session)
        await auth.startUnsaved(with: .init(accessToken: "A", refreshToken: "R"))
        do { try await auth.storeTokens() } catch { throw XCTSkip("Keychain unavailable: \(error)") }
        addTeardownBlock { await auth.deleteTokens() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainService.service,
            kSecAttrAccount as String: "abs.tokens.\(id)",
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var result: AnyObject?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let items = try XCTUnwrap(result as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertNotEqual(items.first?[kSecAttrSynchronizable as String] as? Bool, true)
    }

    /// beads_mobilemusic-9per: deleting the account also deletes a synced copy an older version
    /// left, so the move to this device can't bring it back.
    func testDeletingTheAccountAlsoDeletesASyncedCopy() async throws {
        let id = "9per-\(UUID().uuidString)"
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainService.service,
            kSecAttrAccount as String: "abs.tokens.\(id)",
        ]
        var synced = base
        synced[kSecAttrSynchronizable as String] = true
        synced[kSecValueData as String] = Data("old".utf8)
        let added = SecItemAdd(synced as CFDictionary, nil)
        guard added == errSecSuccess else { throw XCTSkip("No synced items here: \(added)") }
        addTeardownBlock { KeychainService.delete(for: "abs.tokens.\(id)") }
        let auth = AudiobookshelfAuth(host: URL(string: "https://abs.example.com")!, username: "alice",
                                      password: "sesame", providerID: id, session: session)
        await auth.deleteTokens()
        var query = base
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, nil), errSecItemNotFound)
    }

    /// beads_mobilemusic-fhvr: on Apple TV an SSO account without tokens says SSO isn't supported
    /// there; iPhone and iPad still ask to sign in again.
    func testAnSSOAccountWithoutTokensOnAppleTV() {
        XCTAssertEqual(AudiobookshelfAuth.noSignIn(ssoSupported: true).errorDescription,
                       "Your session expired. Please sign in again.")
        XCTAssertEqual(AudiobookshelfAuth.noSignIn(ssoSupported: false).errorDescription,
                       "Single sign-on isn't supported on Apple TV. Add this Audiobookshelf account with a username and password to use it here.")
        XCTAssertTrue(AudiobookshelfAuth.ssoSupported, "this test runs on iOS")
    }

    // MARK: - 401 on an authed request → refresh → retry succeeds

    func testAuthorizedRequestRetriesAfter401() async throws {
        let auth = makeAuth(seed: .init(accessToken: "STALE", refreshToken: "R1"))
        // 1) first authed GET → 401
        // 2) refresh → new tokens
        // 3) retried GET → 200
        MockURLProtocolHandler.responseQueue = [
            .init(json: "{}", statusCode: 401),
            .init(json: #"{"user":{"accessToken":"FRESH"},"refreshToken":"R2"}"#),
            .init(json: #"{"ok":true}"#, statusCode: 200),
        ]

        var req = URLRequest(url: URL(string: "https://abs.example.com/api/libraries")!)
        req.httpMethod = "GET"
        let (_, http) = try await auth.authorizedData(for: req)

        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(stored["k"]?.accessToken, "FRESH")
        XCTAssertEqual(stored["k"]?.refreshToken, "R2")

        // The retried GET must use the refreshed access token, not the stale one.
        let retryAuth = MockURLProtocolHandler.capturedRequests.last?
            .value(forHTTPHeaderField: "Authorization")
        XCTAssertEqual(retryAuth, "Bearer FRESH")
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.count, 3)
    }

    // MARK: - ymf.2: two concurrent 401s coalesce into ONE refresh, no logout

    func testConcurrent401sRefreshOnce() async throws {
        let auth = makeAuth(seed: .init(accessToken: "STALE", refreshToken: "R1"))

        // Route by request: refresh POST → new pair; authed GET with the stale
        // token → 401; authed GET with the fresh token → 200. Order-independent,
        // so it's deterministic under concurrency.
        MockURLProtocolHandler.responder = { req in
            if req.url?.path.hasSuffix("/auth/refresh") == true {
                return .init(json: #"{"user":{"accessToken":"FRESH"},"refreshToken":"R2"}"#)
            }
            let bearer = req.value(forHTTPHeaderField: "Authorization")
            return bearer == "Bearer FRESH"
                ? .init(json: #"{"ok":true}"#, statusCode: 200)
                : .init(json: "{}", statusCode: 401)
        }

        func fire() async throws -> Int {
            var req = URLRequest(url: URL(string: "https://abs.example.com/api/libraries")!)
            req.httpMethod = "GET"
            return try await auth.authorizedData(for: req).1.statusCode
        }

        async let a = fire()
        async let b = fire()
        let (ra, rb) = try await (a, b)

        XCTAssertEqual(ra, 200)
        XCTAssertEqual(rb, 200)
        XCTAssertNotNil(stored["k"], "no forced logout — tokens must survive")
        XCTAssertEqual(stored["k"]?.accessToken, "FRESH")
        XCTAssertEqual(stored["k"]?.refreshToken, "R2")

        let refreshCount = MockURLProtocolHandler.capturedRequests
            .filter { $0.url?.path.hasSuffix("/auth/refresh") == true }.count
        XCTAssertEqual(refreshCount, 1, "concurrent 401s must trigger exactly one refresh")
    }

    // MARK: - Every screen and the player have their own client for the same account

    func testAnotherClientHasRefreshed() async throws {
        let player = makeAuth(seed: .init(accessToken: "STALE", refreshToken: "R1"))
        _ = await player.currentAccessToken()
        stored["k"] = .init(accessToken: "FRESH", refreshToken: "R2")
        MockURLProtocolHandler.responder = { req in
            if req.url?.path.hasSuffix("/auth/refresh") == true {
                guard req.value(forHTTPHeaderField: "x-refresh-token") == "R2" else { return .init(json: "{}", statusCode: 401) }
                return .init(json: #"{"user":{"accessToken":"FRESH2"},"refreshToken":"R3"}"#)
            }
            let bearer = req.value(forHTTPHeaderField: "Authorization")
            return .init(json: "{}", statusCode: bearer == "Bearer FRESH2" ? 200 : 401)
        }
        let request = URLRequest(url: URL(string: "https://abs.example.com/api/me")!)
        let status = try? await player.authorizedData(for: request).1.statusCode
        XCTAssertEqual(status, 200)
        XCTAssertEqual(stored["k"]?.refreshToken, "R3")
    }

    func testAnotherClientRefreshesAtTheSameTime() async throws {
        let player = makeAuth(seed: .init(accessToken: "STALE", refreshToken: "R1"))
        MockURLProtocolHandler.responder = { req in
            if req.url?.path.hasSuffix("/auth/refresh") == true {
                self.stored["k"] = .init(accessToken: "FRESH", refreshToken: "R2")
                return .init(json: "{}", statusCode: 401)  // R1 has just been used
            }
            let bearer = req.value(forHTTPHeaderField: "Authorization")
            return .init(json: "{}", statusCode: bearer == "Bearer FRESH" ? 200 : 401)
        }
        let request = URLRequest(url: URL(string: "https://abs.example.com/api/me")!)
        let status = try? await player.authorizedData(for: request).1.statusCode
        XCTAssertEqual(status, 200)
        XCTAssertEqual(stored["k"]?.refreshToken, "R2")
    }

    /// The tokens held here and the stored ones have both expired.
    func testRequestsAtOnceWhenTheStoredTokenHasExpiredToo() async throws {
        for count in [2, 4] {
            let auth = makeAuth(seed: .init(accessToken: "OLD", refreshToken: "R1"))
            _ = await auth.currentAccessToken()
            stored["k"] = .init(accessToken: "OLDER", refreshToken: "R2")
            MockURLProtocolHandler.reset()
            MockURLProtocolHandler.responder = { req in
                if req.url?.path.hasSuffix("/auth/refresh") == true {
                    usleep(200_000)  // the other requests are refused meanwhile
                    guard req.value(forHTTPHeaderField: "x-refresh-token") == "R2" else { return .init(json: "{}", statusCode: 401) }
                    return .init(json: #"{"user":{"accessToken":"FRESH"},"refreshToken":"R3"}"#)
                }
                return .init(json: "{}", statusCode: req.value(forHTTPHeaderField: "Authorization") == "Bearer FRESH" ? 200 : 401)
            }
            let request = URLRequest(url: URL(string: "https://abs.example.com/api/me")!)
            let statuses = try await withThrowingTaskGroup(of: Int.self) { group in
                for _ in 0..<count { group.addTask { try await auth.authorizedData(for: request).1.statusCode } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            XCTAssertEqual(statuses, Array(repeating: 200, count: count))
            let refreshes = MockURLProtocolHandler.capturedRequests.filter { $0.url?.path.hasSuffix("/auth/refresh") == true }
            XCTAssertEqual(refreshes.count, 1)
        }
    }

    /// Refused before the other client has stored its new tokens: the next request finds them.
    func testAnotherClientStoresItsTokensAfterTheRefusal() async throws {
        let player = makeAuth(seed: .init(accessToken: "STALE", refreshToken: "R1"), password: "")
        MockURLProtocolHandler.responder = { req in
            .init(json: "{}", statusCode: req.value(forHTTPHeaderField: "Authorization") == "Bearer FRESH" ? 200 : 401)
        }
        let refused = await status(player)
        XCTAssertNil(refused)
        stored["k"] = .init(accessToken: "FRESH", refreshToken: "R2")
        let next = await status(player)
        XCTAssertEqual(next, 200)
    }

    // MARK: - Whose tokens (beads_mobilemusic-9san with -yf64)

    /// Takes each refresh token once, as the real one does.
    private final class Server {
        var users: [String: String] = [:]  // by refresh token that still works
        var access: Set<String> = []
        var sent: [String] = []            // refresh tokens
        var isOffline = false
        private var count = 0

        func signIn(_ user: String) -> AudiobookshelfAuth.Tokens {
            count += 1
            users["R\(count)"] = user
            access.insert("A\(count)")
            return .init(accessToken: "A\(count)", refreshToken: "R\(count)")
        }

        func answer(_ req: URLRequest) -> MockURLProtocolHandler.Response {
            if isOffline { return .init(json: "", statusCode: -1) }
            guard req.url?.path == "/auth/refresh" else {
                let token = req.value(forHTTPHeaderField: "Authorization")?.dropFirst("Bearer ".count)
                return .init(json: "{}", statusCode: access.contains(String(token ?? "")) ? 200 : 401)
            }
            let token = req.value(forHTTPHeaderField: "x-refresh-token") ?? ""
            sent.append(token)
            guard let user = users.removeValue(forKey: token) else { return .init(json: "{}", statusCode: 401) }
            let pair = signIn(user)
            return .init(json: "{\"user\":{\"accessToken\":\"\(pair.accessToken)\"},\"refreshToken\":\"\(pair.refreshToken)\"}")
        }
    }

    private func startServer() -> Server {
        let server = Server()
        MockURLProtocolHandler.reset()
        MockURLProtocolHandler.responder = server.answer
        return server
    }

    /// nil: it failed.
    private func status(_ auth: AudiobookshelfAuth) async -> Int? {
        try? await auth.authorizedData(for: URLRequest(url: URL(string: "https://abs.example.com/api/me")!)).1.statusCode
    }

    private func assertWorks(_ auth: AudiobookshelfAuth, _ what: String, line: UInt = #line) async {
        let status = await status(auth)
        XCTAssertEqual(status, 200, what, line: line)
    }

    func testTheLibraryAndThePlayerRefreshInTurn() async {
        let server = startServer()
        let library = makeAuth(seed: server.signIn("a"), password: ""), player = makeAuth(password: "")
        for (index, client) in [library, player, player, library, player].enumerated() {
            server.access = []
            await assertWorks(client, "\(index)")
        }
        XCTAssertEqual(server.sent.count, 5)
        XCTAssertEqual(server.users[stored["k"]?.refreshToken ?? ""], "a")
    }

    func testTheLibraryAndThePlayerRefreshAtOnce() async {
        for round in 0..<30 {
            let server = startServer()
            let clients = [makeAuth(seed: server.signIn("a"), password: ""), makeAuth(password: "")]
            server.access = []
            // Two requests each.
            await withTaskGroup(of: Void.self) { group in
                for client in clients + clients { group.addTask { _ = await self.status(client) } }
            }
            for client in clients { await assertWorks(client, "round \(round)") }
            XCTAssertEqual(server.users[stored["k"]?.refreshToken ?? ""], "a", "round \(round)")
        }
    }

    private enum SignIn: CaseIterable { case sameUser, otherUser, otherServer, sso }

    /// A book is open, the library has refreshed since, and then the account is signed in to
    /// again. Only the same user's player goes on with the new tokens, and the new sign-in
    /// works in each case, whoever refreshes first.
    func testASignInWhileABookIsOpen() async throws {
        for signIn in SignIn.allCases {
            for isPlayerFirst in [true, false] {
                let what = "\(signIn), player first: \(isPlayerFirst)"
                let server = startServer()
                let password = signIn == .sso ? "" : "p", name = signIn == .sso ? "" : "a"
                let player = makeAuth(seed: server.signIn("a"), username: name, password: password)
                let library = makeAuth(username: name, password: password)
                server.access = []
                await assertWorks(library, what)

                let new = makeAuth(host: signIn == .otherServer ? "https://other.example.com" : "https://abs.example.com",
                                   username: signIn == .otherUser ? "b" : name, password: password)
                let pair = server.signIn("new")
                await new.startUnsaved(with: pair)
                try await new.storeTokens()
                server.access = []
                if !isPlayerFirst { await assertWorks(new, what) }
                let playerStatus = await status(player)
                XCTAssertEqual(playerStatus, signIn == .sameUser ? 200 : nil, what)
                XCTAssertEqual(server.users[stored["k"]?.refreshToken ?? ""], "new", what)
                if signIn != .sameUser { XCTAssertFalse(isPlayerFirst && server.sent.contains(pair.refreshToken), what) }
                for client in signIn == .sameUser ? [new, player, player, new] : [new, new] {
                    server.access = []
                    await assertWorks(client, what)
                }
                XCTAssertEqual(server.users[stored["k"]?.refreshToken ?? ""], "new", what)
            }
        }
    }

    /// The player has its own tokens, which still work: it goes on with them.
    func testAPlayerWithWorkingTokensGoesOnAfterAnotherUsersSignIn() async throws {
        let server = startServer()
        let player = makeAuth(seed: server.signIn("a"))
        let new = makeAuth(username: "b")
        let pair = server.signIn("b")
        await new.startUnsaved(with: pair)
        try await new.storeTokens()
        for _ in 0..<2 {
            server.access = []
            await assertWorks(player, "player")
            XCTAssertEqual(stored["k"], pair)
        }
        await assertWorks(new, "new")
    }

    /// The account could not be saved, so the sign-in is taken back.
    func testAnUndoneSignInWhileABookIsOpen() async throws {
        for user in ["a", "b"] {
            let server = startServer()
            let player = makeAuth(seed: server.signIn("a"), username: "a"), library = makeAuth(username: "a")
            let new = makeAuth(username: user)
            await new.startUnsaved(with: server.signIn("new"))
            try await new.storeTokens()
            await new.undoStoreTokens()
            for client in [library, player, library] {
                server.access = []
                await assertWorks(client, user)
            }
            XCTAssertEqual(server.users[stored["k"]?.refreshToken ?? ""], "a", user)
        }
    }

    /// The account is a's, then b's, then a's again, but that last save is undone. a's player
    /// went on with the new sign-in meanwhile: it must not use b's tokens afterwards.
    func testAnUndoneSignInNeverGivesThePlayerAnotherUsersTokens() async throws {
        let server = startServer()
        let player = makeAuth(seed: server.signIn("a"), username: "a")
        let other = makeAuth(username: "b")
        let otherPair = server.signIn("b")
        await other.startUnsaved(with: otherPair)
        try await other.storeTokens()
        let again = makeAuth(username: "a")
        await again.startUnsaved(with: server.signIn("a"))
        try await again.storeTokens()
        server.access = []
        await assertWorks(player, "with the new sign-in")
        await again.undoStoreTokens()
        XCTAssertEqual(stored["k"], otherPair)

        server.access = []
        _ = await status(player)
        _ = await status(makeAuth(username: "a"))
        XCTAssertFalse(server.sent.contains(otherPair.refreshToken))
        XCTAssertEqual(stored["k"], otherPair)
        await assertWorks(other, "b")
    }

    /// No signal while the player refreshes: nothing is lost, and it works again afterwards.
    func testNoNetworkDuringTheRefresh() async throws {
        for change in ["none", "library refreshed", "same user", "other user", "undone", "delete all"] {
            let server = startServer()
            let player = makeAuth(seed: server.signIn("a"), username: "a", password: "")
            let new = makeAuth(username: change == "other user" ? "b" : "a", password: "")
            switch change {
            case "none": break
            case "library refreshed":
                server.access = []
                await assertWorks(new, change)
            case "delete all": AudiobookshelfAuth.deleteAllTokens { self.stored["k"] = nil }
            default:
                await new.startUnsaved(with: server.signIn("new"))
                try await new.storeTokens()
                if change == "undone" { await new.undoStoreTokens() }
            }
            server.access = []
            let before = stored["k"]
            server.isOffline = true
            let offline = await status(player)
            XCTAssertNil(offline, change)
            XCTAssertEqual(stored["k"], before, change)
            server.isOffline = false
            await assertWorks(player, change)
            if change == "delete all" { XCTAssertNil(stored["k"]) } else { await assertWorks(new, change) }
        }
    }

    /// Whatever the server answers, or if it doesn't.
    func testDeleteAllDuringARefresh() async {
        for status in [200, 401, 500, -1] {
            MockURLProtocolHandler.reset()
            let player = makeAuth(seed: .init(accessToken: "A1", refreshToken: "R1"))
            MockURLProtocolHandler.responder = { _ in
                AudiobookshelfAuth.deleteAllTokens { self.stored["k"] = nil }
                return .init(json: #"{"user":{"accessToken":"A2"},"refreshToken":"R2"}"#, statusCode: status)
            }
            try? await player.refresh()
            XCTAssertNil(stored["k"], "\(status)")
        }
    }

    // MARK: - Only a refusal signs out

    func testOnlyARefusalDeletesTheTokens() async {
        let pair = AudiobookshelfAuth.Tokens(accessToken: "A1", refreshToken: "R1")
        for status in [400, 401, 403] {
            let auth = makeAuth(seed: pair)
            MockURLProtocolHandler.responseQueue = [.init(json: "{}", statusCode: status)]
            do {
                try await auth.refresh()
                XCTFail("\(status)")
            } catch AudiobookshelfAuth.AuthError.reauthRequired {
                XCTAssertNil(stored["k"], "\(status)")
            } catch {
                XCTFail("\(status): \(error)")
            }
        }
        // 200: a hotel's sign-in page, say.
        for status in [nil, 200, 404, 408, 429, 500, 503] {
            let what = status.map(String.init) ?? "no network"
            MockURLProtocolHandler.reset()
            let auth = makeAuth(seed: pair)
            let request = URLRequest(url: URL(string: "https://abs.example.com/api/me")!)
            MockURLProtocolHandler.responder = { req in
                if req.url?.path.hasSuffix("/auth/refresh") == true { return .init(json: "<html>", statusCode: status ?? -1) }
                return .init(json: "{}", statusCode: 401)
            }
            do {
                _ = try await auth.authorizedData(for: request)
                XCTFail(what)
            } catch AudiobookshelfAuth.AuthError.reauthRequired {
                XCTFail("asked to sign in again: \(what)")
            } catch {
                XCTAssertFalse("\(error)".contains("abs.example"), what)  // it is logged
            }
            let token = await auth.currentAccessToken()
            XCTAssertEqual(stored["k"], pair, what)
            XCTAssertEqual(token, "A1", what)

            // It is tried again, and works.
            MockURLProtocolHandler.responder = { req in
                if req.url?.path.hasSuffix("/auth/refresh") == true {
                    return .init(json: #"{"user":{"accessToken":"FRESH"},"refreshToken":"R2"}"#)
                }
                return .init(json: "{}", statusCode: req.value(forHTTPHeaderField: "Authorization") == "Bearer FRESH" ? 200 : 401)
            }
            let again = try? await auth.authorizedData(for: request).1.statusCode
            XCTAssertEqual(again, 200, what)
            XCTAssertEqual(stored["k"]?.refreshToken, "R2", what)
        }
    }

    // MARK: - ymf.5: background download 401 → force a fresh token to re-enqueue

    func testRefreshedAccessTokenRotatesForStaleToken() async throws {
        let auth = makeAuth(seed: .init(accessToken: "STALE", refreshToken: "R1"))
        MockURLProtocolHandler.responseQueue = [
            .init(json: #"{"user":{"accessToken":"FRESH"},"refreshToken":"R2"}"#)
        ]
        let token = await auth.refreshedAccessToken(stale: "STALE")
        XCTAssertEqual(token, "FRESH", "a stale download token forces a rotation to the fresh one")
        XCTAssertEqual(stored["k"]?.refreshToken, "R2")
    }

    func testRefreshedAccessTokenNilWhenRefreshFails() async {
        let auth = makeAuth(seed: .init(accessToken: "STALE", refreshToken: "R1"))
        MockURLProtocolHandler.responseQueue = [.init(json: "{}", statusCode: 401)]
        let token = await auth.refreshedAccessToken(stale: "STALE")
        XCTAssertNil(token, "a failed refresh returns nil so the caller fails the file, not loops")
    }

    func testConcurrentRefreshedAccessTokenCoalesces() async throws {
        // Two file tasks 401 on the same stale token — one refresh, both get FRESH.
        let auth = makeAuth(seed: .init(accessToken: "STALE", refreshToken: "R1"))
        MockURLProtocolHandler.responder = { req in
            if req.url?.path.hasSuffix("/auth/refresh") == true {
                return .init(json: #"{"user":{"accessToken":"FRESH"},"refreshToken":"R2"}"#)
            }
            return .init(json: "{}", statusCode: 401)
        }
        async let a = auth.refreshedAccessToken(stale: "STALE")
        async let b = auth.refreshedAccessToken(stale: "STALE")
        let (ta, tb) = await (a, b)
        XCTAssertEqual(ta, "FRESH")
        XCTAssertEqual(tb, "FRESH")
        let refreshCount = MockURLProtocolHandler.capturedRequests
            .filter { $0.url?.path.hasSuffix("/auth/refresh") == true }.count
        XCTAssertEqual(refreshCount, 1, "concurrent file-task 401s must trigger exactly one refresh")
    }
}
