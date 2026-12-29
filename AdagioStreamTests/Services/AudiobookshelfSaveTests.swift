import XCTest
@testable import AdagioStream

/// beads_mobilemusic-o4eg (tv3y): tokens are stored only together with the account they
/// belong to. A rejected or cancelled try leaves the stored ones as they were.
@MainActor
final class AudiobookshelfSaveTests: XCTestCase {
    private typealias Tokens = AudiobookshelfAuth.Tokens

    private final class TokenStore: @unchecked Sendable {
        var tokens: Tokens?
        var rejected: Tokens?

        /// Like KeychainService: a failed save leaves the old item.
        func save(_ new: Tokens) throws {
            if new == rejected { throw KeychainService.KeychainError.saveFailed(-34018) }
            tokens = new
        }
    }

    private let store = TokenStore()
    private let id = UUID()
    private let old = Tokens(accessToken: "old-access", refreshToken: "old-refresh")
    private let new = Tokens(accessToken: "new-access", refreshToken: "new-refresh")

    override func setUp() async throws { MockURLProtocolHandler.reset() }
    override func tearDown() async throws { MockURLProtocolHandler.reset() }

    func testRejectedSignInToAnotherHostKeepsTheOldTokens() async {
        let manager = makeManager(stored: account("good"))
        answer(librariesStatus: 403)
        await manager.saveNewProvider(account("bad"), ssoTokens: new)
        XCTAssertEqual(store.tokens, old)
        XCTAssertEqual(manager.providers.map(\.type), [account("good").type])
        assertErrorHoldsNoToken(manager)
    }

    func testRejectedPasswordEditKeepsTheOldTokens() async {
        let manager = makeManager(stored: account("good", password: "p"))
        answer(librariesStatus: 500)
        await manager.updateProvider(account("bad", password: "p"))
        XCTAssertEqual(store.tokens, old)
        assertErrorHoldsNoToken(manager)
    }

    /// The server answers 401, also to the refresh, which clears the tokens being checked.
    func testExpiredNewTokensDoNotClearTheOldOnes() async {
        let manager = makeManager(stored: account("good"))
        answer(librariesStatus: 401)
        await manager.saveNewProvider(account("bad"), ssoTokens: new)
        XCTAssertEqual(store.tokens, old)
        assertErrorHoldsNoToken(manager)
    }

    func testRejectedFirstTryLeavesNoTokens() async {
        for password in ["", "p"] {
            let manager = makeManager(stored: nil)
            answer(librariesStatus: 403)
            let tokens: Tokens? = password.isEmpty ? new : nil
            await manager.saveNewProvider(account("bad", password: password), ssoTokens: tokens)
            XCTAssertNil(store.tokens, "password: \(password)")
            XCTAssertTrue(manager.providers.isEmpty)
        }
    }

    func testCancelledSignInKeepsTheOldTokens() async {
        let manager = makeManager(stored: account("good"))
        answer(librariesStatus: 200)
        let save = Task { await manager.saveNewProvider(account("other"), ssoTokens: new) }
        save.cancel()
        _ = await save.value
        XCTAssertEqual(store.tokens, old)
        XCTAssertEqual(manager.providers.map(\.type), [account("good").type])
    }

    func testAcceptedSignInStoresTheNewTokens() async {
        for password in ["", "p"] {
            let tokens: Tokens? = password.isEmpty ? new : nil
            for stored in [nil, account("good", password: password)] {
                let manager = makeManager(stored: stored)
                answer(librariesStatus: 200)
                let saved = account("other", password: password)
                await manager.saveNewProvider(saved, ssoTokens: tokens)
                XCTAssertNil(manager.error)
                XCTAssertEqual(store.tokens, new)
                XCTAssertEqual(manager.providers.map(\.type), [saved.type])
            }
        }
    }

    func testTokensThatCannotBeStoredRejectTheSave() async {
        store.rejected = new
        for password in ["", "p"] {
            let tokens: Tokens? = password.isEmpty ? new : nil
            for stored in [nil, account("good", password: password)] {
                let manager = makeManager(stored: stored)
                answer(librariesStatus: 200)
                await manager.saveNewProvider(account("other", password: password), ssoTokens: tokens)
                XCTAssertEqual(manager.providers.map(\.type), [stored?.type].compactMap { $0 })
                XCTAssertEqual(store.tokens, stored == nil ? nil : old)
                XCTAssertEqual(manager.error, "The sign-in could not be stored on this device. The account was not saved.")
            }
        }
    }

    /// The tokens were stored, then the account list could not be: both stay as they were.
    func testAnAccountThatCannotBeStoredKeepsTheOldTokens() async {
        for stored in [nil, account("good")] {
            let manager = makeManager(stored: stored, isWritable: false)
            answer(librariesStatus: 200)
            await manager.saveNewProvider(account("other"), ssoTokens: new)
            XCTAssertEqual(store.tokens, stored == nil ? nil : old)
            XCTAssertEqual(manager.providers.map(\.type), [stored?.type].compactMap { $0 })
            assertErrorHoldsNoToken(manager)
        }
    }

    func testDeletingAnAccountDeletesItsTokens() async {
        for isWritable in [true, false] {
            let manager = makeManager(stored: account("good"), isWritable: isWritable)
            await manager.deleteProvider(account("good"))
            XCTAssertEqual(manager.providers.isEmpty, isWritable)
            XCTAssertEqual(store.tokens, isWritable ? nil : old)
        }
    }

    /// beads_mobilemusic-vlhf (Android beads_adagio-295): its downloads go with it; not when nothing was deleted.
    func testDeletingAnAccountDeletesItsDownloads() async {
        for isWritable in [true, false] {
            let manager = makeManager(stored: account("good"), isWritable: isWritable)
            var deleted: [String] = []
            manager.deleteDownloads = { deleted.append($0) }
            await manager.deleteProvider(account("good"))
            XCTAssertEqual(deleted, isWritable ? [account("good").id.uuidString] : [])
        }
    }

    /// beads_mobilemusic-yf64: each screen has its own `AudiobookshelfAuth`, so a refresh can
    /// end after another one deleted the account.
    func testARefreshThatEndsAfterTheDeleteStoresNothing() async throws {
        let provider = account("old")
        let manager = makeManager(stored: provider)
        let refreshing = try XCTUnwrap(manager.audiobookshelfAuthMaker?(provider))
        let (refresh, finish) = await startRefresh(refreshing)
        let wasDeleted = await manager.deleteProvider(provider)
        XCTAssertTrue(wasDeleted)
        finish()
        try await refresh.value
        XCTAssertNil(store.tokens)

        // The same account can be added again.
        answer(librariesStatus: 200)
        let wasSaved = await manager.addProvider(account("old", password: "p"))
        XCTAssertTrue(wasSaved)
        XCTAssertEqual(store.tokens, new)
    }

    /// Delete All My Data knows no account IDs, so it covers every sign-in in use.
    func testARefreshThatEndsAfterDeleteAllStoresNothing() async throws {
        let provider = account("old")
        let manager = makeManager(stored: provider)
        let auth = try XCTUnwrap(manager.audiobookshelfAuthMaker?(provider))
        let (refresh, finish) = await startRefresh(auth)
        AudiobookshelfAuth.deleteAllTokens { self.store.tokens = nil }
        finish()
        try await refresh.value
        XCTAssertNil(store.tokens)
    }

    /// The player still has the sign-in from before: it may neither replace nor clear the new one.
    func testAnOlderSignInLeavesTheNewTokensAlone() async throws {
        let provider = account("old")
        for status in [200, 401] {
            let manager = makeManager(stored: provider)
            let older = try XCTUnwrap(manager.audiobookshelfAuthMaker?(provider))
            let (refresh, finish) = await startRefresh(older, status: status)
            let signIn = try XCTUnwrap(manager.audiobookshelfAuthMaker?(provider))
            let pair = Tokens(accessToken: "signed-in", refreshToken: "signed-in-refresh")
            await signIn.startUnsaved(with: pair)
            try await signIn.storeTokens()
            finish()
            _ = await refresh.result
            XCTAssertEqual(store.tokens, pair, "answer \(status)")

            // The new sign-in itself goes on.
            answerRefresh()
            try await signIn.refresh()
            XCTAssertEqual(store.tokens, new)
        }
    }

    /// The account was not saved after all: the older sign-in is the current one again.
    func testAnUndoneSignInLetsTheOlderOneGoOn() async throws {
        let provider = account("old")
        let manager = makeManager(stored: provider)
        let older = try XCTUnwrap(manager.audiobookshelfAuthMaker?(provider))
        let signIn = try XCTUnwrap(manager.audiobookshelfAuthMaker?(provider))
        await signIn.startUnsaved(with: Tokens(accessToken: "x", refreshToken: "y"))
        try await signIn.storeTokens()
        await signIn.undoStoreTokens()
        XCTAssertEqual(store.tokens, old)
        answerRefresh()
        try await older.refresh()
        XCTAssertEqual(store.tokens, new)
    }

    private func answerRefresh(status: Int = 200) {
        MockURLProtocolHandler.reset()
        MockURLProtocolHandler.responder = { _ in
            .init(json: "{\"user\":{\"accessToken\":\"new-access\"},\"refreshToken\":\"new-refresh\"}", statusCode: status)
        }
    }

    /// A refresh that has sent its request and gets the answer after `finish`.
    private func startRefresh(
        _ auth: AudiobookshelfAuth, status: Int = 200
    ) async -> (refresh: Task<Void, Error>, finish: () -> Void) {
        let started = expectation(description: "refresh started")
        let answer = DispatchSemaphore(value: 0)
        MockURLProtocolHandler.reset()
        MockURLProtocolHandler.responder = { _ in
            started.fulfill()
            _ = answer.wait(timeout: .now() + 5)
            return .init(json: "{\"user\":{\"accessToken\":\"new-access\"},\"refreshToken\":\"new-refresh\"}", statusCode: status)
        }
        let refresh = Task { try await auth.refresh() }
        await fulfillment(of: [started], timeout: 5)
        return (refresh, { _ = answer.signal() })
    }

    /// Renaming an SSO account has no new sign-in: it is checked with the stored tokens,
    /// and a refreshed pair is kept even if the check then fails (the old pair is used up).
    func testSavingAnSSOAccountWithoutSigningInUsesTheStoredTokens() async {
        let manager = makeManager(stored: account("good"))
        MockURLProtocolHandler.responder = { request in
            if request.url?.path == "/auth/refresh" {
                return .init(json: "{\"accessToken\":\"new-access\",\"refreshToken\":\"new-refresh\"}")
            }
            let isNew = request.value(forHTTPHeaderField: "Authorization") == "Bearer new-access"
            return .init(json: "{}", statusCode: isNew ? 500 : 401)
        }
        await manager.updateProvider(account("good"))
        XCTAssertEqual(store.tokens, new)
    }

    /// beads_mobilemusic-piby (Android's `accountEdited` in `updateAccount`): an edit tells the book
    /// place queue whose places they were and whose they are now, once it is stored.
    func testAnEditTellsTheBookPlacesTheOldAndNewOwner() async {
        let manager = makeManager(stored: account("good", password: "p"))
        var edits: [(ABSPlaceOwner, ABSPlaceOwner)] = []
        manager.bookPlacesEdited = { edits.append(($0, $1)) }
        answer(librariesStatus: 200)
        await manager.updateProvider(account("other", password: "p"))
        XCTAssertNil(manager.error)
        XCTAssertEqual(edits.map(\.0.server), ["good.example"])
        XCTAssertEqual(edits.map(\.1.server), ["other.example"])
        XCTAssertEqual(edits.map(\.0.account), [id.uuidString])
        XCTAssertEqual(edits.map(\.1.users), [["name u"]])

        answer(librariesStatus: 500)
        await manager.updateProvider(account("bad", password: "p"))
        XCTAssertEqual(edits.count, 1, "nothing is told when the edit isn't stored")
    }

    /// beads_mobilemusic-zytt (Android's `keepDownloadPlaces`): the downloads' places are kept for the
    /// user before the edit, from the stored sign-in, before anything of the edit is stored.
    func testAnEditKeepsTheDownloadPlacesBeforeAnythingIsStored() async {
        let manager = makeManager(stored: account("good", password: "p"))
        var kept: [(ABSPlaceOwner, [String], storedHost: String?, storedTokens: Tokens?)] = []
        manager.keepDownloadPlaces = { [unowned manager] old, users in
            guard case .audiobookshelf(let host, _, _) = manager.providers.first?.type else { return XCTFail("no account") }
            kept.append((old, users, host.host, self.store.tokens))
        }
        answer(librariesStatus: 200)
        let saved = await manager.updateProvider(asUser("v"))
        XCTAssertTrue(saved)
        XCTAssertEqual(kept.map(\.0.users), [["name u"]], "the account's user before the edit")
        XCTAssertEqual(kept.map(\.0.account), [id.uuidString])
        XCTAssertEqual(kept.map(\.1), [["name v"]])
        XCTAssertEqual(kept.map(\.storedHost), ["good.example"])
        XCTAssertEqual(kept.map(\.storedTokens), [old], "the new sign-in isn't stored yet")
        XCTAssertEqual(store.tokens, new)
    }

    /// The places could not be kept: nothing of the edit is saved, with the storage error.
    func testAnEditWhoseDownloadPlacesCannotBeKeptSavesNothing() async {
        let manager = makeManager(stored: account("good", password: "p"))
        var edits = 0
        manager.bookPlacesEdited = { _, _ in edits += 1 }
        manager.keepDownloadPlaces = { _, _ in throw KeychainService.KeychainError.saveFailed(-1) }
        answer(librariesStatus: 200)
        let saved = await manager.updateProvider(asUser("v"))
        XCTAssertFalse(saved)
        XCTAssertEqual(manager.error, "Your accounts could not be saved on this device, so nothing was changed. Try again.")
        XCTAssertEqual(manager.providers.map(\.type), [account("good", password: "p").type])
        XCTAssertEqual(store.tokens, old)
        XCTAssertEqual(edits, 0, "the queued places aren't moved either")
    }

    // MARK: - Helpers

    /// The stored account, signed in as `username` instead.
    private func asUser(_ username: String) -> Provider {
        Provider(id: id, name: "Books", type: .audiobookshelf(host: URL(string: "https://good.example")!, username: username, password: "p"))
    }

    private func account(_ host: String, password: String = "") -> Provider {
        let url = URL(string: "https://\(host).example")!
        let type = Provider.ProviderType.audiobookshelf(host: url, username: password.isEmpty ? "" : "u", password: password)
        return Provider(id: id, name: "Books", type: type)
    }

    private func makeManager(stored: Provider?, isWritable: Bool = true) -> ProviderManager {
        store.tokens = stored == nil ? nil : old
        let playlists = CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in })
        let accounts = ProviderStore(read: { nil }, save: { _ in
            if !isWritable { throw KeychainService.KeychainError.saveFailed(-25308) }
        })
        let manager = ProviderManager(
            automaticallyLoad: false, customPlaylistManager: playlists, store: accounts
        )
        manager.sxmChannelMatcher = { _, _ in }
        if let stored { manager.providers = [stored] }
        let store = self.store
        manager.audiobookshelfAuthMaker = { provider in
            guard case .audiobookshelf(let host, let username, let password) = provider.type else {
                fatalError("not an Audiobookshelf account")
            }
            return AudiobookshelfAuth(
                host: host, username: username, password: password,
                providerID: provider.id.uuidString,
                session: MockURLProtocolHandler.makeSession(),
                loadTokens: { _ in store.tokens },
                saveTokens: { tokens, _ in try store.save(tokens) },
                clearTokens: { _ in store.tokens = nil }
            )
        }
        return manager
    }

    /// Login always works and returns `new`; the library list answers with `librariesStatus`.
    private func answer(librariesStatus: Int) {
        MockURLProtocolHandler.reset()
        MockURLProtocolHandler.responder = { request in
            switch request.url?.path {
            case "/login":
                return .init(json: "{\"user\":{\"accessToken\":\"new-access\"},\"refreshToken\":\"new-refresh\"}")
            case "/api/libraries":
                return .init(json: "{\"libraries\":[]}", statusCode: librariesStatus)
            default:
                return .init(json: "{}", statusCode: 401)
            }
        }
    }

    private func assertErrorHoldsNoToken(_ manager: ProviderManager, line: UInt = #line) {
        let error = manager.error ?? ""
        XCTAssertFalse(error.isEmpty, line: line)
        for token in [old.accessToken, old.refreshToken, new.accessToken, new.refreshToken] {
            XCTAssertFalse(error.contains(token), line: line)
        }
    }
}
