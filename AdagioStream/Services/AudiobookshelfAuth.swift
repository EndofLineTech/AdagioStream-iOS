import Foundation

/// One source of truth for resolving an Audiobookshelf server-relative path
/// against a host, preserving any reverse-proxy subpath in `host`.
///
/// `URL(string:relativeTo:)` can't be used: an absolute-path reference (leading
/// `/`) REPLACES the base's entire path, so a subpath host like
/// `https://h/audiobookshelf` loses `/audiobookshelf`. Every ABS URL builder
/// (API, stream/cover, login, refresh) routes through here so the bug is fixed
/// in exactly one place (beads_mobilemusic-ymf.1).
enum AudiobookshelfURL {
    static func resolve(host: URL, path: String, query: [String: String] = [:]) -> URL? {
        guard var components = URLComponents(url: host, resolvingAgainstBaseURL: false) else {
            return nil
        }
        // host.path (trailing "/" trimmed) + request path (leading "/" ensured):
        // no double slash, and a root host (empty path) still yields "/...".
        let base = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        let suffix = path.hasPrefix("/") ? path : "/" + path
        components.path = base + suffix
        if !query.isEmpty {
            // Percent-encode values ourselves rather than letting `.queryItems` do
            // it: `URLComponents.queryItems` leaves `+`, `/`, and `=` UN-encoded
            // (they're legal query chars per RFC 3986), but ABS's server decodes
            // the query with express/`qs`, which turns a literal `+` into a SPACE.
            // A Google OIDC auth code often contains `+` (and `/`, `=`); with the
            // stock encoder the code arrives at `/auth/openid/callback` corrupted,
            // and ABS returns 500 `invalid_grant (Malformed auth code)`
            // (beads_mobilemusic-zq2). Encoding `+/=` explicitly makes the wire
            // form survive express's decode intact — matching the official app's
            // `encodeURIComponent`. Fixed in the shared builder so every ABS URL
            // (tokens/passwords too) round-trips these chars safely.
            components.percentEncodedQueryItems = query.map { key, value in
                URLQueryItem(
                    name: key.addingPercentEncoding(withAllowedCharacters: .absQueryValueAllowed) ?? key,
                    value: value.addingPercentEncoding(withAllowedCharacters: .absQueryValueAllowed) ?? value
                )
            }
        }
        return components.url
    }
}

private extension CharacterSet {
    /// `urlQueryAllowed` minus the sub-delimiters that break either query parsing
    /// or express's decode: `+` (→ space in `qs`), `/` `=` `&` `?` `#` (delimiters
    /// or ambiguous). Everything left in the set stays literal; the rest is
    /// percent-encoded, so each value is decoded exactly once server-side.
    static let absQueryValueAllowed: CharacterSet = {
        var s = CharacterSet.urlQueryAllowed
        s.remove(charactersIn: "+/=&?#")
        return s
    }()
}

/// The order of sign-ins and deletes per stored item. The stored tokens say whose they are
/// (`Tokens.account`); for those that don't say which user (SSO, or stored by an older version),
/// an `AudiobookshelfAuth` from before the account was deleted or signed in to again may neither
/// use nor change them. It goes on with the tokens it has: a refresh token works once, so
/// sending the new sign-in's would end that.
private final class TokenOwners: @unchecked Sendable {
    static let shared = TokenOwners()
    private let lock = NSLock()
    private var count = 0
    private var lastByKey: [String: Int] = [:]
    private var lastOfAll = 0

    var now: Int { lock.withLock { count } }

    /// Deletes the tokens under `key`; nil: all of them.
    func delete(_ key: String?, _ clear: () -> Void) {
        lock.withLock {
            count += 1
            if let key { lastByKey[key] = count } else { lastOfAll = count }
            clear()
        }
    }

    /// Runs `body` with whether nothing happened to `key` after `start`, and the count for a
    /// new `since`.
    func check<T>(_ key: String, since start: Int, _ body: (_ isCurrent: Bool, _ now: Int) throws -> T) rethrows -> T {
        try lock.withLock { try body(last(key) <= start, count) }
    }

    /// Runs `change` if nothing happened to `key` after `start`; then the caller is the only
    /// owner. The result is for its `since` and for `undo`.
    func takeOver(_ key: String, since start: Int, _ change: () throws -> Void) rethrows -> (now: Int, before: Int)? {
        try lock.withLock {
            let before = last(key)
            guard before <= start else { return nil }
            try change()
            count += 1
            lastByKey[key] = count
            return (count, before)
        }
    }

    /// Makes the owners from before `takeOver` current again, unless something happened since.
    func undo(_ key: String, _ taken: (now: Int, before: Int), _ change: () -> Void) {
        lock.withLock {
            guard last(key) == taken.now else { return }
            lastByKey[key] = taken.before
            change()
        }
    }

    private func last(_ key: String) -> Int { max(lastByKey[key] ?? 0, lastOfAll) }
}

/// Audiobookshelf JWT auth: login, refresh with token rotation, and a
/// 401 → refresh → retry wrapper. JWT-only (min server 2.26.0); no legacy
/// static-token fallback per PO decision.
///
/// Host/username/password live in the `Provider` record. The access + refresh
/// tokens are session secrets and are persisted to the Keychain, keyed per
/// provider id, on this device only: each device signs in on its own, so two
/// devices never spend each other's refresh token (beads_mobilemusic-9per). The
/// refresh token is ROTATED on every refresh — the new value is persisted each time.
///
/// This is an `actor` so concurrent requests can't run two refreshes at once
/// or read a half-written token pair.
public actor AudiobookshelfAuth {

    // MARK: - Token pair

    public struct Tokens: Codable, Equatable {
        public var accessToken: String
        public var refreshToken: String
        /// Host and user name of the account they were stored for (host only for SSO); nil when
        /// stored by a version before 283. Never logged.
        var account: String?

        public init(accessToken: String, refreshToken: String) {
            self.accessToken = accessToken
            self.refreshToken = refreshToken
        }

        /// The same pair, whoever it was stored for.
        public static func == (lhs: Tokens, rhs: Tokens) -> Bool {
            lhs.accessToken == rhs.accessToken && lhs.refreshToken == rhs.refreshToken
        }
    }

    /// Non-token user info captured from the login payload (permissions +
    /// progress) for later epics. Not persisted here.
    public struct Session: Equatable {
        public var tokens: Tokens
        public var canDownload: Bool
        public var mediaProgress: [ABSMediaProgressDTO]

        public static func == (lhs: Session, rhs: Session) -> Bool {
            lhs.tokens == rhs.tokens && lhs.canDownload == rhs.canDownload
        }
    }

    // MARK: - Errors

    public enum AuthError: Error, LocalizedError {
        case invalidURL
        case loginFailed(statusCode: Int)
        case refreshFailed(statusCode: Int)
        /// The server refused the refresh — caller must force re-login (tokens cleared).
        case reauthRequired
        case malformedResponse
        case tokensNotStored
        /// An SSO account without tokens on Apple TV, which can't sign in with SSO (beads_mobilemusic-fhvr).
        case ssoNotSupported
        case network(Error)

        public var errorDescription: String? {
            switch self {
            case .invalidURL: return "Invalid server URL."
            case .loginFailed(let code): return "Login failed (HTTP \(code)). Check your username and password."
            case .refreshFailed(let code): return "Session refresh failed (HTTP \(code))."
            case .reauthRequired: return "Your session expired. Please sign in again."
            case .malformedResponse: return "The server response was not in the expected format."
            case .tokensNotStored: return "The sign-in could not be stored on this device. The account was not saved."
            case .ssoNotSupported: return "Single sign-on isn't supported on Apple TV. Add this Audiobookshelf account with a username and password to use it here."
            case .network(let e): return "Cannot reach the server: \(e.localizedDescription)"
            }
        }
    }

    // MARK: - Stored properties

    public let host: URL
    private let username: String
    private let password: String
    private let session: URLSession
    /// The account's ID on the phone, the provider's.
    nonisolated let providerID: String
    /// Keychain key under which this provider's tokens are stored.
    private let tokenStoreKey: String
    /// See `TokenOwners`.
    private var ownerSince = TokenOwners.shared.now

    private var tokens: Tokens?
    /// True while an account is checked before it is saved: tokens stay in memory.
    private var isUnsaved = false
    /// What `storeTokens()` replaced, for `undoStoreTokens()`.
    private var replacedTokens: Tokens?
    private var taken: (now: Int, before: Int)?
    /// See `Tokens.account`.
    private var account: String { "\(host.absoluteString) \(username)" }

    /// Coalesces concurrent refreshes. Two authed requests near expiry both 401
    /// on the same stale access token; without this the second refresh would POST
    /// the already-rotated (now-invalid) refresh token, get rejected, and clear
    /// the freshly-rotated pair — forcing a full re-login (ymf.2). The first 401
    /// starts this task; concurrent callers await it instead of starting a second.
    private var inFlightRefresh: Task<Void, Error>?

    // MARK: - Injection seams (tests override these; production uses Keychain)

    private let loadTokens: (String) -> Tokens?
    private let saveTokens: (Tokens, String) throws -> Void
    private let clearTokens: (String) -> Void

    // MARK: - Init

    /// - Parameters:
    ///   - providerID: Provider UUID string — namespaces the Keychain token entry.
    ///   - session: Injectable for tests. Default uses a 15s request timeout.
    public init(
        host: URL,
        username: String,
        password: String,
        providerID: String,
        session: URLSession? = nil,
        loadTokens: ((String) -> Tokens?)? = nil,
        saveTokens: ((Tokens, String) throws -> Void)? = nil,
        clearTokens: ((String) -> Void)? = nil
    ) {
        self.host = host
        self.username = username
        self.password = password
        self.providerID = providerID
        self.tokenStoreKey = Self.tokenKeyPrefix + providerID
        self.session = session ?? AudiobookshelfAuth.makeDefaultSession()
        self.loadTokens = loadTokens ?? AudiobookshelfAuth.keychainLoad
        self.saveTokens = saveTokens ?? AudiobookshelfAuth.keychainSave
        self.clearTokens = clearTokens ?? AudiobookshelfAuth.keychainClear
        let stored = self.loadTokens(tokenStoreKey)
        // Never another account's (`mayUse`).
        self.tokens = stored?.account == nil || stored?.account == "\(host.absoluteString) \(username)" ? stored : nil
    }

    // MARK: - Login

    /// `POST /login` with `x-return-tokens: true` so the refresh token comes in
    /// the body. Persists the returned token pair and returns the session.
    @discardableResult
    public func login() async throws -> Session {
        // OIDC/SSO providers have no password — an empty password means the
        // Keychain tokens were lost. Never POST empty creds (that returns a 401
        // "check your username and password", which is wrong for SSO); demand
        // re-auth so the UI routes back to the SSO flow.
        guard !password.isEmpty else { throw Self.noSignIn() }
        guard let url = AudiobookshelfURL.resolve(host: host, path: "/login") else { throw AuthError.invalidURL }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("true", forHTTPHeaderField: "x-return-tokens")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "username": username,
            "password": password,
        ])

        let (data, response) = try await perform(req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw AuthError.loginFailed(statusCode: code)
        }

        let payload: LoginResponse
        do {
            payload = try JSONDecoder().decode(LoginResponse.self, from: data)
        } catch {
            throw AuthError.malformedResponse
        }
        guard let access = payload.user?.accessToken,
              let refresh = payload.refreshToken ?? payload.user?.refreshToken else {
            throw AuthError.malformedResponse
        }

        let pair = Tokens(accessToken: access, refreshToken: refresh)
        persist(pair)
        return Session(
            tokens: pair,
            canDownload: payload.user?.permissions?.download ?? false,
            mediaProgress: payload.user?.mediaProgress ?? []
        )
    }

    /// An SSO account without tokens: sign in again, or on Apple TV, which has no SSO sign-in,
    /// that it can't be used there (PO decision, beads_mobilemusic-fhvr).
    static func noSignIn(ssoSupported: Bool = ssoSupported) -> AuthError {
        ssoSupported ? .reauthRequired : .ssoNotSupported
    }

    #if os(tvOS)
    static let ssoSupported = false
    #else
    static let ssoSupported = true
    #endif

    // MARK: - Authenticated request

    /// Runs an authenticated request, injecting `Authorization: Bearer`. On a
    /// 401 it refreshes once (rotating the refresh token), retries, and returns
    /// the retried response. If no tokens are present it logs in first.
    ///
    /// - Parameter build: Builds the request from a base `URLRequest` whose URL
    ///   is already `endpoint` resolved against `host`. Callers set method,
    ///   query, and body; auth headers are added here.
    public func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if tokens == nil { tokens = storedTokens() }
        if tokens == nil {
            _ = try await login()
        }
        guard var access = tokens?.accessToken else { throw AuthError.reauthRequired }

        var req = request
        req.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        var (data, response) = try await perform(req)
        var http = response as? HTTPURLResponse

        if http?.statusCode == 401 {
            try await refreshIfNeeded(staleAccessToken: access)  // throws .reauthRequired on failure
            guard let newAccess = tokens?.accessToken else { throw AuthError.reauthRequired }
            access = newAccess
            var retry = request
            retry.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
            (data, response) = try await perform(retry)
            http = response as? HTTPURLResponse
        }

        guard let finalHTTP = http else { throw AuthError.malformedResponse }
        return (data, finalHTTP)
    }

    /// Current access token, for building token-in-query URLs (streaming, cover
    /// art) where headers can't be set. `nil` until first login.
    public func currentAccessToken() -> String? { tokens?.accessToken }

    /// Who signed in, for `AudiobookshelfAPI.placeOwner()` (beads_mobilemusic-jl5g): the server's
    /// user ID, which every Audiobookshelf token names (single sign-on too), then the user name.
    /// Never logged or stored.
    func users() -> [String] {
        if tokens == nil { tokens = storedTokens() }
        let id = [tokens?.accessToken, tokens?.refreshToken].lazy.compactMap { $0.flatMap(Self.userID) }.first
        return [id.map { "id \($0)" }, username.isEmpty ? nil : "name \(username.lowercased())"].compactMap { $0 }
    }

    /// The `userId` in a token's payload. Its signature isn't checked: the token is the app's own.
    static func userID(in token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["userId"] as? String, !id.isEmpty else { return nil }
        return id
    }

    /// Forces a token rotation and returns the fresh access token. Used when a
    /// background download task 401s on a snapshot token that went stale while
    /// OS-deferred (ymf.5). Reuses the same coalesced refresh as the 401-retry
    /// path so a wave of file-task 401s triggers exactly one refresh. Returns
    /// `nil` if reauth is required (refresh failed / no tokens).
    public func refreshedAccessToken(stale: String?) async -> String? {
        do {
            try await refreshIfNeeded(staleAccessToken: stale ?? tokens?.accessToken ?? "")
        } catch {
            return nil
        }
        return tokens?.accessToken
    }

    /// Call first when checking an account that isn't saved yet. The stored tokens may belong
    /// to the account it replaces, so nothing is written or cleared until `storeTokens()`.
    /// `pair` comes from an SSO sign-in; a password account passes nil and logs in.
    public func startUnsaved(with pair: Tokens?) {
        isUnsaved = true
        tokens = pair
    }

    /// The account passed its check and is being saved: store its tokens. From here on,
    /// refresh and 401-retry work the same for SSO and password accounts. If this throws,
    /// the account must not be saved.
    public func storeTokens() throws {
        guard isUnsaved, let tokens else { return }
        do {
            taken = try TokenOwners.shared.takeOver(tokenStoreKey, since: ownerSince) {
                replacedTokens = loadTokens(tokenStoreKey)
                try saveTokens(stamped(tokens), tokenStoreKey)
            }
        } catch {
            throw AuthError.tokensNotStored
        }
        isUnsaved = false
        if let taken { ownerSince = taken.now }
    }

    /// The account itself could not be saved: the stored tokens are again what they were
    /// before `storeTokens()`.
    func undoStoreTokens() {
        guard let taken else { return }
        self.taken = nil
        isUnsaved = true
        TokenOwners.shared.undo(tokenStoreKey, taken) {
            if let replacedTokens {
                try? saveTokens(replacedTokens, tokenStoreKey)
            } else {
                clearTokens(tokenStoreKey)
            }
        }
    }

    /// The account was deleted: also a synced copy an older version left, which the move to this
    /// device (`KeychainSyncMigrator.moveTokensToThisDevice`) would otherwise bring back.
    func deleteTokens() {
        tokens = nil
        TokenOwners.shared.delete(tokenStoreKey) {
            clearTokens(tokenStoreKey)
            KeychainService.delete(for: tokenStoreKey)
        }
    }

    /// Delete All My Data. `clear` is a test seam.
    static func deleteAllTokens(_ clear: () -> Void = { KeychainService.deleteAll() }) {
        TokenOwners.shared.delete(nil, clear)
    }

    // MARK: - Refresh (rotates the refresh token)

    /// Refreshes at most once for a wave of concurrent 401s. If someone already
    /// rotated the token since this caller's 401 (its access token changed), the
    /// caller just retries with the new token — no refresh. Otherwise it joins
    /// (or starts) the single in-flight refresh. Preserves `refresh()`'s
    /// failure contract.
    private func refreshIfNeeded(staleAccessToken: String) async throws {
        // Someone else already refreshed while we were suspended — reuse it.
        if let current = tokens?.accessToken, current != staleAccessToken { return }

        if let existing = inFlightRefresh {
            try await existing.value
            return
        }
        let task = Task {
            do {
                try await self.refresh()
            } catch AuthError.reauthRequired {
                // Another client refreshed at the same time: go on with its tokens.
                if self.tokens == nil { throw AuthError.reauthRequired }
            }
        }
        inFlightRefresh = task
        defer { inFlightRefresh = nil }
        try await task.value
    }

    /// `POST /auth/refresh` with `x-refresh-token`. Persists the ROTATED pair on
    /// success. Only a refusal (400, 401, 403) clears the tokens and throws
    /// `.reauthRequired`; after anything else they can be tried again.
    public func refresh() async throws {
        // Each client of the account has its own copy, and a refresh token works
        // once: what is stored is the latest. It becomes `tokens` only when
        // refused: requests waiting for this would take it for the new pair.
        guard let latest = storedTokens() ?? tokens else { throw AuthError.reauthRequired }
        guard let url = AudiobookshelfURL.resolve(host: host, path: "/auth/refresh") else { throw AuthError.invalidURL }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(latest.refreshToken, forHTTPHeaderField: "x-refresh-token")

        let (data, response) = try await perform(req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        if [400, 401, 403].contains(status) {
            tokens = latest
            forgetTokens()
            throw AuthError.reauthRequired
        }
        guard (200...299).contains(status) else { throw AuthError.refreshFailed(statusCode: status) }

        guard let payload = try? JSONDecoder().decode(RefreshResponse.self, from: data),
              let access = payload.user?.accessToken ?? payload.accessToken,
              let newRefresh = payload.refreshToken ?? payload.user?.refreshToken else {
            throw AuthError.malformedResponse
        }

        persist(Tokens(accessToken: access, refreshToken: newRefresh))
    }

    // MARK: - Token persistence

    private func persist(_ pair: Tokens) {
        tokens = pair
        guard !isUnsaved else { return }
        try? TokenOwners.shared.check(tokenStoreKey, since: ownerSince) { isCurrent, _ in
            if mayUse(loadTokens(tokenStoreKey), isCurrent: isCurrent) { try saveTokens(stamped(pair), tokenStoreKey) }
        }
    }

    private func storedTokens() -> Tokens? {
        guard !isUnsaved else { return nil }
        return TokenOwners.shared.check(tokenStoreKey, since: ownerSince) { isCurrent, now in
            guard let stored = loadTokens(tokenStoreKey), mayUse(stored, isCurrent: isCurrent) else { return nil }
            // Not when allowed as the same user: if that sign-in is undone, the tokens from
            // before it (another user's, maybe without `account`) would then count as ours.
            if isCurrent { ownerSince = now }
            return stored
        }
    }

    /// Another account's tokens never; the same user's always; others (SSO, which doesn't say
    /// who signed in, none, or from an older version) only if nothing happened since `ownerSince`.
    private func mayUse(_ stored: Tokens?, isCurrent: Bool) -> Bool {
        guard let owner = stored?.account else { return isCurrent }
        return owner == account && (isCurrent || !username.isEmpty)
    }

    private func stamped(_ pair: Tokens) -> Tokens {
        var pair = pair
        pair.account = account
        return pair
    }

    /// The server refused `tokens`.
    private func forgetTokens() {
        let refused = tokens?.refreshToken
        tokens = storedTokens()
        guard tokens?.refreshToken == refused else { return }  // newer, from another client, or not ours
        tokens = nil
        TokenOwners.shared.check(tokenStoreKey, since: ownerSince) { isCurrent, _ in
            guard let stored = loadTokens(tokenStoreKey), stored.refreshToken == refused,
                  mayUse(stored, isCurrent: isCurrent) else { return }
            clearTokens(tokenStoreKey)
        }
    }

    // MARK: - Networking helper

    private func perform(_ req: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: req)
        } catch {
            // Without the address, which would end up in the log.
            let error = error as NSError
            throw AuthError.network(NSError(domain: error.domain, code: error.code,
                                            userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]))
        }
    }

    // MARK: - Keychain default token store

    /// Keys of the stored tokens: this, then the provider id.
    static let tokenKeyPrefix = "abs.tokens."

    /// On this device only. A synced copy left by an older version is never read, spent or
    /// deleted here; `KeychainSyncMigrator.moveTokensToThisDevice` moves it.
    private static func keychainLoad(_ key: String) -> Tokens? {
        guard let data = KeychainService.load(for: key, deviceOnly: true) else { return nil }
        return try? JSONDecoder().decode(Tokens.self, from: data)
    }

    private static func keychainSave(_ tokens: Tokens, _ key: String) throws {
        try KeychainService.save(JSONEncoder().encode(tokens), for: key, deviceOnly: true)
    }

    private static func keychainClear(_ key: String) {
        KeychainService.delete(for: key, deviceOnly: true)
    }

    static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.urlCache = nil   // every request carries a token or a login; nothing is kept (gjuk)
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }
}

// MARK: - Login / refresh response DTOs

/// `POST /login` response. `refreshToken` is top-level when `x-return-tokens`
/// is set; some server versions also echo it under `user`. `accessToken` lives
/// under `user`.
struct LoginResponse: Decodable {
    let user: ABSUserDTO?
    let refreshToken: String?
}

/// `POST /auth/refresh` response — shape mirrors login (token fields may sit
/// top-level or under `user` depending on server version).
struct RefreshResponse: Decodable {
    let user: ABSUserDTO?
    let accessToken: String?
    let refreshToken: String?
}

/// The `user` object from login/refresh.
public struct ABSUserDTO: Decodable {
    public let accessToken: String?
    public let refreshToken: String?
    public let permissions: ABSPermissionsDTO?
    public let mediaProgress: [ABSMediaProgressDTO]?
}

/// `user.permissions` — only `download` is captured for later epics.
public struct ABSPermissionsDTO: Decodable {
    public let download: Bool?
}
