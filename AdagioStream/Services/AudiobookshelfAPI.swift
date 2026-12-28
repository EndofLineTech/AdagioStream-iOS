import CryptoKit
import os
import Foundation
import UIKit

/// Audiobookshelf REST client. Mirrors `NavidromeAPI`'s value-type shape, but
/// auth is JWT via `AudiobookshelfAuth` (Bearer header, 401 → refresh → retry)
/// rather than per-request salt/hash query params.
///
/// All GET requests route through `auth.authorizedData(for:)` so the access
/// token is injected and rotated transparently. Streaming URLs (where headers
/// can't be set) take the token as a `?token=` query param; cover URLs don't
/// (2vs3, see `ABSCoverAccounts`).
///
/// `contentUrl` and cover paths from the server are SERVER-RELATIVE — every URL
/// builder here resolves against the provider base URL so reverse-proxy
/// subpaths work.
public struct AudiobookshelfAPI {

    // MARK: - Errors

    public enum APIError: Error, LocalizedError {
        case invalidURL
        case auth(AudiobookshelfAuth.AuthError)
        case serverError(statusCode: Int)
        case decodingError(Error)

        public var errorDescription: String? {
            switch self {
            case .invalidURL: return "Invalid server URL."
            case .auth(let e): return e.errorDescription
            case .serverError(let code): return "Server error (HTTP \(code))."
            case .decodingError(let e): return "Data error: \(e.localizedDescription)"
            }
        }
    }

    // MARK: - Stored properties

    public let host: URL
    public let auth: AudiobookshelfAuth

    public init(host: URL, auth: AudiobookshelfAuth) {
        self.host = host
        self.auth = auth
    }

    /// Whose places this account may send or go on from (beads_mobilemusic-jl5g): the account,
    /// and its user on its server. A place stores the account's ID and only a hash of the user,
    /// the server and the item, never the login.
    func placeOwner() async -> ABSPlaceOwner {
        ABSPlaceOwner(account: auth.providerID, server: ABSPlaceOwner.server(host), users: await auth.users(),
                      dotted: ABSPlaceOwner.server(host, keepingDot: true))
    }

    // MARK: - Libraries

    /// `GET /api/libraries`, filtered by `mediaType` (per-library flag, not a
    /// query filter — the server has no server-side media-type filter).
    public func libraries(mediaType: String) async throws -> [ABSLibraryDTO] {
        let response: ABSLibrariesResponse = try await get("/api/libraries")
        return response.libraries.filter { $0.mediaType == mediaType }
    }

    /// `GET /api/libraries`, filtered to `mediaType == "book"`.
    public func bookLibraries() async throws -> [ABSLibraryDTO] {
        try await libraries(mediaType: "book")
    }

    /// `GET /api/libraries`, filtered to `mediaType == "podcast"`.
    public func podcastLibraries() async throws -> [ABSLibraryDTO] {
        try await libraries(mediaType: "podcast")
    }

    /// `GET /api/libraries/{id}/items` — full book list for one library.
    /// `limit=0` returns all; `minified=1` keeps the payload small.
    public func items(inLibrary libraryID: String, sort: String = "media.metadata.title") async throws -> [ABSLibraryItemDTO] {
        let response: ABSLibraryItemsResponse = try await get(
            "/api/libraries/\(libraryID)/items",
            query: [
                "limit": "0",
                "page": "0",
                "minified": "1",
                "sort": sort,
            ]
        )
        return response.results
    }

    /// `GET /api/items/{id}?expanded=1&include=progress` — item detail with this
    /// user's progress embedded and full `media.chapters[]`.
    public func item(id: String) async throws -> ABSLibraryItemDTO {
        try await get("/api/items/\(id)", query: ["expanded": "1", "include": "progress"])
    }

    /// Whether this user's server has the item, for the progress queue (Android's `hasItem`, beads_adagio-nvm4):
    /// `GET /api/items/{id}`, not expanded, and only its `id` read, so an item of any shape counts. False on a
    /// 403, 404 or 410: not there, or not this user's. Throws on any other answer, such as a 5xx, no answer or
    /// one that isn't this item (a Wi-Fi's sign-in page): it says nothing of the item, and the flush stops.
    func hasItem(id: String) async throws -> Bool {
        guard let url = buildURL("/api/items/\(id)", query: [:]) else { throw APIError.invalidURL }
        let (data, http): (Data, HTTPURLResponse)
        do {
            (data, http) = try await auth.authorizedData(for: URLRequest(url: url))
        } catch let authError as AudiobookshelfAuth.AuthError {
            throw APIError.auth(authError)
        }
        switch http.statusCode {
        case 200...299:
            let found: ABSIdentified
            do { found = try JSONDecoder().decode(ABSIdentified.self, from: data) } catch { throw APIError.decodingError(error) }
            guard found.id == id else { throw APIError.serverError(statusCode: http.statusCode) }
            return true
        case 403, 404, 410: return false
        default: throw APIError.serverError(statusCode: http.statusCode)
        }
    }

    /// When this user's progress for `key` was last updated on the server, for the progress queue (Android's
    /// `getProgress`, beads_adagio-u5bp): nil when it has none (404) or doesn't say. Throws on any other answer,
    /// and on one that isn't progress: the flush stops and every place is kept.
    func progressLastUpdate(for key: ABSEpisodeProgressKey) async throws -> Int64? {
        do {
            let progress: ABSMediaProgressDTO = try await get(key.progressPath)
            return progress.lastUpdate
        } catch APIError.serverError(statusCode: 404) {
            return nil
        }
    }

    /// Whether the server knows this user (`GET /api/me`): when not, a 404 is from a wrong address or a proxy.
    func knowsUser() async -> Bool { (try? await get("/api/me") as ABSIdentified) != nil }

    /// `GET /api/me` — the current user, including `permissions.download`. Used
    /// to gate the download affordance (E3 / mkj.1). The server still 403s the
    /// file endpoint if the permission is missing, so this is a UI hint only.
    public func canDownload() async -> Bool {
        guard let me: ABSUserDTO = try? await get("/api/me") else { return false }
        return me.permissions?.download ?? false
    }

    // MARK: - Media URLs (token-in-query — no headers possible)

    /// Cover art URL: `GET /api/items/{id}/cover?width=&format=#abs-account=<id>`, with no token
    /// (2vs3): `ImageCacheService` fetches it with this account's Bearer header. Returns `nil`
    /// until first login (no access token yet).
    public func coverURL(itemID: String, width: Int = 400, format: String = "webp") async -> URL? {
        guard await auth.currentAccessToken() != nil,
              let url = buildURL("/api/items/\(itemID)/cover", query: ["width": String(width), "format": format]),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        ABSCoverAccounts.register(auth)
        components.fragment = ABSCoverAccounts.marker + auth.providerID
        return components.url
    }

    /// The cover's bytes for a download (gjuk): token in the header, refreshed on a 401, never in
    /// the URL. The auth session keeps no URLCache.
    public func coverData(itemID: String, width: Int = 400, format: String = "webp") async throws -> Data {
        guard let url = buildURL("/api/items/\(itemID)/cover", query: ["width": String(width), "format": format]) else {
            throw APIError.invalidURL
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, http) = try await auth.authorizedData(for: req)
        guard (200...299).contains(http.statusCode) else { throw APIError.serverError(statusCode: http.statusCode) }
        return data
    }

    /// Resolves a SERVER-RELATIVE content path (e.g. from `contentUrl`) against
    /// the provider base URL and appends the access token. Absolute paths and
    /// reverse-proxy subpaths both resolve correctly.
    public func streamURL(contentPath: String) async -> URL? {
        guard let token = await auth.currentAccessToken() else { return nil }
        return buildURL(contentPath, query: ["token": token])
    }

    // MARK: - Per-file download (E3 / mkj.1)

    /// URL for `GET /api/items/{id}/file/{ino}/download`. The access token goes
    /// on the `Authorization: Bearer` header (set by the download task), not the
    /// query — short-lived JWTs shouldn't leak into URLs/logs.
    public func fileDownloadURL(itemID: String, ino: String) -> URL? {
        buildURL("/api/items/\(itemID)/file/\(ino)/download", query: [:])
    }

    /// Current access token for authorizing a background download task. Returns
    /// `nil` before first login; routes through the auth actor so a live token
    /// (post-refresh) is used.
    public func currentAccessToken() async -> String? {
        await auth.currentAccessToken()
    }

    /// Forces a token refresh and returns the fresh access token, for re-authing a
    /// background download task that 401'd on a stale snapshot token (ymf.5).
    public func refreshedAccessToken(stale: String?) async -> String? {
        await auth.refreshedAccessToken(stale: stale)
    }

    // MARK: - Batched progress sync (E3 / mkj.2)

    /// `PATCH /api/me/progress/batch/update` — flushes queued offline progress in
    /// one request. Body is a BARE JSON array of per-book progress objects
    /// (confirmed against the ABS `MeController.batchUpdateMediaProgress`
    /// source). Returns the HTTP status; does not throw on non-2xx so the caller
    /// can decide whether to keep the queue.
    @discardableResult
    public func batchUpdateProgress(_ updates: [ABSProgressUpdate]) async throws -> Int {
        guard !updates.isEmpty else { return 200 }
        let payload = updates.map { u -> [String: Any] in
            var entry: [String: Any] = [
                "libraryItemId": u.libraryItemId,
                "currentTime": u.currentTime,
                "duration": u.duration,
                "progress": u.progress,
                "isFinished": u.isFinished,
                "lastUpdate": u.lastUpdate,
            ]
            // episodeId is only present for podcast episodes — books must keep
            // serializing exactly as before (no episodeId key at all).
            if let episodeId = u.episodeId {
                entry["episodeId"] = episodeId
            }
            return entry
        }
        guard let url = buildURL("/api/me/progress/batch/update", query: [:]) else { throw APIError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "PATCH"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (_, http) = try await auth.authorizedData(for: req)
            return http.statusCode
        } catch let authError as AudiobookshelfAuth.AuthError {
            throw APIError.auth(authError)
        }
    }

    // MARK: - Playback session (E2 / yu8.2, yu8.3)

    /// MIME types VLC direct-plays. Sent wide so the server returns direct-play
    /// tracks (playMethod 0) instead of transcoding — self-hosted boxes choke on
    /// HLS transcode and have known seek-stall bugs.
    public static let supportedMimeTypes = [
        "audio/mpeg", "audio/mp3",
        "audio/mp4", "audio/m4b", "audio/m4a", "audio/aac", "audio/x-m4a", "audio/x-m4b",
        "audio/flac", "audio/x-flac",
        "audio/wav", "audio/x-wav", "audio/aiff", "audio/x-aiff",
        "audio/ogg", "audio/opus",
    ]

    /// `POST /api/items/{id}/play` (books) or `POST /api/items/{id}/play/{episodeId}`
    /// (podcast episodes, E2 / 72i.1) — opens a playback session. Routes through
    /// `ABSEpisodeProgressKey.playPath` so the episode-vs-book path difference
    /// lives in the one adapter, not duplicated here. The response carries the
    /// global resume `currentTime`, the direct-play `audioTracks[]`, chapters,
    /// and the session id used for sync/close.
    public func openPlaybackSession(itemID: String, episodeID: String? = nil, deviceID: String) async throws -> ABSPlaybackSessionDTO {
        let body: [String: Any] = [
            "deviceInfo": [
                "deviceId": deviceID,
                "clientName": "AdagioStream",
                "clientVersion": "1.0",
            ],
            "mediaPlayer": "VLC",
            "supportedMimeTypes": AudiobookshelfAPI.supportedMimeTypes,
            "forceDirectPlay": false,
            "forceTranscode": false,
        ]
        let path = ABSEpisodeProgressKey(libraryItemId: itemID, episodeId: episodeID).playPath
        return try await post(path, body: body)
    }

    /// `POST /api/session/{id}/sync` — reports progress. `currentTime` is
    /// book-global. Returns the HTTP status so callers can detect a 404
    /// (expired/foreign session → reopen via `/play`). Does not throw on 404.
    @discardableResult
    public func syncSession(sessionID: String, currentTime: Double, timeListened: Double, duration: Double) async throws -> Int {
        let body: [String: Any] = [
            "currentTime": currentTime,
            "timeListened": timeListened,
            "duration": duration,
        ]
        return try await postStatus("/api/session/\(sessionID)/sync", body: body)
    }

    /// `POST /api/session/{id}/close` — always call on stop; open sessions hold
    /// server resources. Best-effort: swallows errors.
    public func closeSession(sessionID: String) async {
        _ = try? await postStatus("/api/session/\(sessionID)/close", body: [:])
    }

    /// `GET /api/me/items-in-progress` — the Continue Listening list.
    public func itemsInProgress() async throws -> [ABSLibraryItemDTO] {
        let response: ABSItemsInProgressResponse = try await get("/api/me/items-in-progress")
        return response.libraryItems
    }

    /// `GET /api/me/progress/{libraryItemId}/{episodeId}` — this user's progress
    /// for one podcast episode. ABS embeds episode progress nowhere in the
    /// episode object (not `media.episodes[]`, not `recentEpisode`); it lives
    /// only in the user's `mediaProgress[]`, so Continue-Listening episodes must
    /// fetch it here to show real progress / resume position. Returns `nil` when
    /// the server 404s (episode never started) or on any error, so a missing
    /// record reads as "unplayed" rather than propagating a failure.
    public func episodeProgress(libraryItemId: String, episodeId: String) async -> ABSMediaProgressDTO? {
        try? await get("/api/me/progress/\(libraryItemId)/\(episodeId)")
    }

    /// Refreshes the access token if the server no longer takes it. What it
    /// answers otherwise doesn't matter.
    func checkToken(for key: ABSEpisodeProgressKey) async {
        let _: ABSMediaProgressDTO? = try? await get(key.progressPath)
    }

    /// `GET /api/me` — the batched alternative to per-episode `episodeProgress`
    /// GETs (E3 / 5aj.1). Returns every one of this user's progress records
    /// (books AND podcast episodes) in one request; each carries
    /// `libraryItemId`/`episodeId` so callers can key it via
    /// `ABSEpisodeProgressIndex.build`. Empty on any error — a failed batch
    /// fetch degrades to "no hydrated progress" (unplayed), same as a 404 on
    /// the single-episode path, rather than failing the whole list load.
    public func allMediaProgress() async -> [ABSMediaProgressDTO] {
        guard let me: ABSUserDTO = try? await get("/api/me") else { return [] }
        return me.mediaProgress ?? []
    }

    // MARK: - Core POST

    /// Authenticated POST that decodes the JSON response as `T`.
    private func post<T: Decodable>(_ path: String, body: [String: Any]) async throws -> T {
        let (data, http) = try await postRaw(path, body: body)
        guard (200...299).contains(http.statusCode) else {
            throw APIError.serverError(statusCode: http.statusCode)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.decodingError(error)
        }
    }

    /// Authenticated POST that discards the body and returns the HTTP status.
    private func postStatus(_ path: String, body: [String: Any]) async throws -> Int {
        let (_, http) = try await postRaw(path, body: body)
        return http.statusCode
    }

    private func postRaw(_ path: String, body: [String: Any]) async throws -> (Data, HTTPURLResponse) {
        guard let url = buildURL(path, query: [:]) else { throw APIError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body.isEmpty ? Data("{}".utf8) : (try? JSONSerialization.data(withJSONObject: body))
        do {
            return try await auth.authorizedData(for: req)
        } catch let authError as AudiobookshelfAuth.AuthError {
            throw APIError.auth(authError)
        }
    }

    // MARK: - Core GET

    /// Authenticated GET that decodes the JSON body as `T`. Routes through the
    /// auth actor so the Bearer token is injected and the 401→refresh→retry
    /// lifecycle is handled.
    private func get<T: Decodable>(_ path: String, query: [String: String] = [:]) async throws -> T {
        guard let url = buildURL(path, query: query) else { throw APIError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"

        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await auth.authorizedData(for: req)
        } catch let authError as AudiobookshelfAuth.AuthError {
            throw APIError.auth(authError)
        }

        guard (200...299).contains(http.statusCode) else {
            throw APIError.serverError(statusCode: http.statusCode)
        }

        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.decodingError(error)
        }
    }

    // MARK: - URL building (server-relative aware)

    /// Builds a URL by prefixing `host`'s path onto `path` (so reverse-proxy
    /// subpaths are preserved). Delegates to the shared
    /// `AudiobookshelfURL.resolve` so API, stream/cover, login, and refresh URLs
    /// all use one implementation.
    func buildURL(_ path: String, query: [String: String]) -> URL? {
        AudiobookshelfURL.resolve(host: host, path: path, query: query)
    }
}

/// Which account a cover URL belongs to (2vs3). A cover URL names its account in the fragment,
/// which is never sent; `ImageCacheService` asks here for that account's auth and fetches the
/// cover with the token in the header, so no token is in a URL, Cache.db, a cache key or a log.
enum ABSCoverAccounts {
    static let marker = "abs-account="
    // ponytail: one entry per account, replaced on each coverURL; a removed account's stays until relaunch (its tokens are gone).
    private static let auths = OSAllocatedUnfairLock<[String: AudiobookshelfAuth]>(initialState: [:])

    static func register(_ auth: AudiobookshelfAuth) {
        auths.withLock { $0[auth.providerID] = auth }
    }

    /// The account's auth, only when the URL is on that account's own server: a token never goes elsewhere.
    static func auth(for url: URL) -> AudiobookshelfAuth? {
        guard let fragment = url.fragment, fragment.hasPrefix(marker),
              let auth = auths.withLock({ $0[String(fragment.dropFirst(marker.count))] }),
              url.scheme == auth.host.scheme, url.host == auth.host.host, url.port == auth.host.port else { return nil }
        return auth
    }
}

/// Only the ID of what the server answered.
private struct ABSIdentified: Decodable { let id: String }

/// The salt of the owner hash (Android's beads_adagio-nvm4): random, one for the app, and in the Keychain
/// on this device only, out of iCloud and backups, so a hash in the backed-up queue file can't be tested
/// against common names. Nil while it can't be read or stored (before the first unlock).
enum ABSPlaceSalt {
    static let keychainKey = "abs-place-salt"
    /// Reads the salt, or makes and stores one; throws when it can't. A test seam.
    static var load: () throws -> Data = loadFromKeychain
    /// How long a failed read stands before the Keychain is asked again: every hash asks.
    static let retryAfter: TimeInterval = 60
    /// Also over the Keychain calls: two threads must not each make and store a salt.
    private static let lock = NSLock()
    private static var cached: Data?
    private static var failedAt: Date?
    /// A read that failed before the first unlock is tried again at the unlock, not a minute later.
    private static let unlocked = NotificationCenter.default.addObserver(
        forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: nil
    ) { _ in
        lock.lock()
        defer { lock.unlock() }
        failedAt = nil
    }

    static func value() -> Data? {
        _ = unlocked
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        if let failedAt, Date().timeIntervalSince(failedAt) < retryAfter { return nil }
        cached = try? load()
        failedAt = cached == nil ? Date() : nil
        return cached
    }

    static func loadFromKeychain() throws -> Data {
        if let stored = try KeychainService.read(for: keychainKey), stored.count == 32 { return stored }
        let new = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }  // none yet, or a damaged one
        try KeychainService.save(new, for: keychainKey, deviceOnly: true)
        return new
    }

    /// Delete All My Data: places hashed with it are gone too.
    static func forget() {
        lock.lock()
        defer { lock.unlock() }
        cached = nil
        failedAt = nil
        KeychainService.delete(for: keychainKey)
    }

    /// Read again at the next use. For tests.
    static func forgetCached() {
        lock.lock()
        defer { lock.unlock() }
        cached = nil
        failedAt = nil
    }
}

/// See `AudiobookshelfAPI.placeOwner()`.
struct ABSPlaceOwner {
    /// The account's ID on the phone: a place always has its account, also when no user is known.
    let account: String
    let server: String
    /// The user ID first, then the user name. Empty when neither is known.
    let users: [String]
    /// The server with the dot at the end of its host that builds before 317 hashed: places they
    /// queued still carry it (beads_mobilemusic-piby). Nil when the host has no such dot.
    var dotted: String? = nil

    /// The server as typed in, with the host in any case and with or without a dot at its end, its
    /// scheme's port or a slash at the end: host, port and path, as two servers can be on one machine
    /// (Android's `server()`). An edit of it moves the account's places along, see
    /// `ABSProgressSyncQueue.accountEdited`. `keepingDot`: as builds before 317 hashed it.
    static func server(_ url: URL, keepingDot: Bool = false) -> String {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let name = parts.host, !name.isEmpty else { return "" }
        var host = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if !keepingDot, !host.contains(":") { host = host.replacingOccurrences(of: "\\.+$", with: "", options: .regularExpression) }
        let defaultPort = ["http": 80, "https": 443][parts.scheme?.lowercased() ?? ""]
        let port = parts.port.flatMap { $0 == defaultPort ? nil : ":\($0)" } ?? ""
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        return (host.contains(":") ? "[\(host)]" : host) + port + path  // IPv6: its port stays apart
    }

    /// This server, then as builds before 317 hashed it when that differs.
    private var servers: [String] { [server] + [dotted].compactMap { $0 }.filter { $0 != server } }

    /// Stands for this server in a "not for" mark on a place in `item`: unlike the account ID, it
    /// outlives removing the account and adding it again (beads_mobilemusic-c2s7, Android's
    /// `serverMark`). Hashed, as the file holds no address. The account ID with no server key.
    func mark(for item: String) -> String { marks(for: item)[0] }

    /// `mark(for:)`, then the marks builds before 317 made for this server.
    func marks(for item: String) -> [String] {
        server.isEmpty ? [account] : servers.map { SHA256.hash(data: Data("\(item) \($0)".utf8)).map { String(format: "%02x", $0) }.joined() }
    }

    /// What a place in `item` stores as its owner: the salted hash of the first user, nil when no user is
    /// known or the salt can't be read (then the place is held for its account only).
    func key(for item: String) -> String? { users.isEmpty ? nil : hashes(item, [users[0]], plain: false).first }

    /// The owner hash by the user ID, the only one another account of the same user may take a place
    /// by: a name can be someone else's on another server with the same key.
    func idKey(for item: String) -> String? { users.first?.hasPrefix("id ") == true ? key(for: item) : nil }

    /// `idKey(for:)`, then as builds before 317 and 332 hashed it. None without the salt.
    func idKeys(for item: String) -> [String] {
        guard users.first?.hasPrefix("id ") == true, ABSPlaceSalt.value() != nil else { return [] }
        return hashes(item, [users[0]], plain: false) + hashes(item, [users[0]], plain: true)
    }

    /// The hashes this account's places in `item` may carry: salted, then the plain ones builds before
    /// 332 stored. The item in the hash keeps the same user's places in two items from looking alike.
    /// None without a server key: '' is no server. None without the salt either: then the user can't
    /// be told, and all the account's places count as its own (Android's `isFor`).
    func keys(for item: String) -> [String] {
        ABSPlaceSalt.value() == nil ? [] : hashes(item, users, plain: false) + plainKeys(for: item)
    }

    /// The plain hashes builds before 332 stored, see `ABSProgressSyncQueue.rekey`.
    func plainKeys(for item: String) -> [String] { hashes(item, users, plain: true) }

    private func hashes(_ item: String, _ users: [String], plain: Bool) -> [String] {
        guard !server.isEmpty else { return [] }
        let salt = plain ? nil : ABSPlaceSalt.value().map { SymmetricKey(data: $0) }
        guard plain || salt != nil else { return [] }
        return servers.flatMap { server in
            users.map { user in
                let text = Data("\(item) \(server) \(user)".utf8)
                let hash = salt.map { Array(HMAC<SHA256>.authenticationCode(for: text, using: $0)) } ?? Array(SHA256.hash(data: text))
                return hash.map { String(format: "%02x", $0) }.joined()
            }
        }
    }
}
