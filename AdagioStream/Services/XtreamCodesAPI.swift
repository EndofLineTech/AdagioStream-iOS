import Foundation

public struct XtreamCodesAPI {
    public let host: URL
    public let username: String
    public let password: String

    /// Injected session — callers pass a stub in tests (mirrors `NavidromeAPI`).
    public let session: URLSession
    /// Delay before the single retry (5xx or decode error). Tests pass `.zero`.
    private let retryDelay: Duration

    public init(
        host: URL,
        username: String,
        password: String,
        session: URLSession? = nil,
        retryDelay: Duration = .seconds(2)
    ) {
        self.host = host
        self.username = username
        self.password = password
        self.session = session ?? URLSession.shared
        self.retryDelay = retryDelay
    }

    public enum APIError: Error, LocalizedError {
        case invalidURL
        case authenticationFailed
        case accountExpired, accountBanned, accountDisabled
        case networkError(Error)
        case decodingError(Error)
        case serverError(statusCode: Int)

        public var errorDescription: String? {
            switch self {
            case .invalidURL: return "Invalid server URL"
            // beads_mobilemusic-uxb.5: match NavidromeAPI / AudiobookshelfAuth's
            // actionable copy instead of a bare "Authentication failed".
            case .authenticationFailed: return "Authentication failed. Check your username and password."
            // Same fixed text as Android; the server's own text is never shown.
            case .accountExpired: return "This account has expired."
            case .accountBanned: return "This account is banned."
            case .accountDisabled: return "This account is disabled."
            case .networkError(let e): return "Network error: \(e.localizedDescription)"
            case .decodingError(let e): return "Data error: \(e.localizedDescription)"
            case .serverError(let code): return "Server error (HTTP \(code))"
            }
        }
    }

    // MARK: - API Responses

    public struct AuthResponse: Codable {
        let userInfo: UserInfo?
        let serverInfo: ServerInfo?

        enum CodingKeys: String, CodingKey {
            case userInfo = "user_info"
            case serverInfo = "server_info"
        }

        public struct UserInfo: Codable {
            let username: String?
            let status: String?
            let auth: Int?
            let allowedOutputFormats: [String]?

            enum CodingKeys: String, CodingKey {
                case username, status, auth
                case allowedOutputFormats = "allowed_output_formats"
            }

            public init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                username = values.textOrNumber(.username)
                status = values.textOrNumber(.status)
                auth = values.textOrNumber(.auth).flatMap { Int($0) }
                allowedOutputFormats = try values.decodeIfPresent([String].self, forKey: .allowedOutputFormats)
            }
        }

        public struct ServerInfo: Codable {
            let url: String?
            let port: String?

            public init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                url = values.textOrNumber(.url)
                port = values.textOrNumber(.port)
            }
        }
    }

    public struct Category: Codable, Identifiable {
        public let categoryID: String
        public let categoryName: String

        public var id: String { categoryID }

        public init(categoryID: String, categoryName: String) {
            self.categoryID = categoryID
            self.categoryName = categoryName
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            categoryID = try values.textOrNumber(.categoryID) ?? values.decode(String.self, forKey: .categoryID)
            categoryName = try values.decode(String.self, forKey: .categoryName)
        }

        enum CodingKeys: String, CodingKey {
            case categoryID = "category_id"
            case categoryName = "category_name"
        }
    }

    public struct LiveStream: Codable {
        public let streamID: Int
        public let name: String?
        public let streamIcon: String?
        public let epgChannelID: String?
        public let categoryID: String?

        public init(
            streamID: Int,
            name: String?,
            streamIcon: String?,
            epgChannelID: String?,
            categoryID: String?
        ) {
            self.streamID = streamID
            self.name = name
            self.streamIcon = streamIcon
            self.epgChannelID = epgChannelID
            self.categoryID = categoryID
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            streamID = try values.textOrNumber(.streamID).flatMap { Int($0) } ?? values.decode(Int.self, forKey: .streamID)
            name = try values.decodeIfPresent(String.self, forKey: .name)
            streamIcon = try values.decodeIfPresent(String.self, forKey: .streamIcon)
            epgChannelID = try values.decodeIfPresent(String.self, forKey: .epgChannelID)
            categoryID = values.textOrNumber(.categoryID)
        }

        enum CodingKeys: String, CodingKey {
            case streamID = "stream_id"
            case name
            case streamIcon = "stream_icon"
            case epgChannelID = "epg_channel_id"
            case categoryID = "category_id"
        }
    }

    // MARK: - API Calls

    public func authenticate() async throws -> AuthResponse {
        guard let url = host.xtreamCodesURL(username: username, password: password, action: "") else {
            throw APIError.invalidURL
        }
        let response: AuthResponse = try await fetch(url)
        // Checked first: panels can still send `auth: 1` for these.
        switch response.userInfo?.status?.lowercased() {
        case "expired": throw APIError.accountExpired
        case "banned": throw APIError.accountBanned
        case "disabled": throw APIError.accountDisabled
        default: break
        }
        guard response.userInfo?.auth == 1 || response.userInfo?.status == "Active" else {
            throw APIError.authenticationFailed
        }
        return response
    }

    public func getLiveCategories() async throws -> [Category] {
        guard let url = host.xtreamCodesURL(username: username, password: password, action: "get_live_categories") else {
            throw APIError.invalidURL
        }
        return try await fetch(url)
    }

    public func getLiveStreams(categoryID: String? = nil) async throws -> [LiveStream] {
        var params: [String: String] = [:]
        if let categoryID {
            params["category_id"] = categoryID
        }
        guard let url = host.xtreamCodesURL(username: username, password: password, action: "get_live_streams", params: params) else {
            throw APIError.invalidURL
        }
        return try await fetch(url)
    }

    // MARK: - Short guide (beads_mobilemusic-xvzl)

    /// Failure cases carry no URL: the request holds the account's username and password.
    /// (`URLError`s do, so they are reduced to their code.)
    public enum ShortGuideError: Error { case invalidURL, badStatus, tooLarge, network(code: Int) }

    static let maxShortEPGBytes = 1_000_000
    static let maxShortEPGEntries = 100
    static let maxShortEPGTitleLength = 200
    static let maxShortEPGDescriptionLength = 2_000
    private static let maxProgrammeLength: TimeInterval = 48 * 3_600

    /// The channel's now/next programmes (no `limit`: the server picks).
    /// One attempt, no retry; callers treat any throw as "no data".
    public func getShortEPG(streamID: Int, epgKey: String) async throws -> [EPGEntry] {
        guard let url = host.xtreamCodesURL(
            username: username, password: password, action: "get_short_epg",
            params: ["stream_id": String(streamID)]
        ) else { throw ShortGuideError.invalidURL }
        do {
            return Self.parseShortEPG(try await shortEPGData(from: url), epgKey: epgKey)
        } catch let error as ShortGuideError {
            throw error
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw ShortGuideError.network(code: (error as NSError).code)
        }
    }

    private func shortEPGData(from url: URL) async throws -> Data {
        let (bytes, response) = try await session.bytes(for: URLRequest(url: url, timeoutInterval: 15))
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw ShortGuideError.badStatus
        }
        guard response.expectedContentLength <= Int64(Self.maxShortEPGBytes) else { throw ShortGuideError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > Self.maxShortEPGBytes { throw ShortGuideError.tooLarge }
        }
        return data
    }

    /// Lenient parse of untrusted server data: anything unusable is skipped, never thrown.
    /// Timestamps are Unix seconds as text or numbers. Ended programmes and repeats
    /// (same start) are dropped, then the rest is sorted by start, then capped.
    static func parseShortEPG(_ data: Data, epgKey: String, now: Date = Date()) -> [EPGEntry] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let listings = root["epg_listings"] as? [Any] else { return [] }
        let now = now.timeIntervalSince1970
        var entries: [EPGEntry] = []
        var starts = Set<TimeInterval>()
        for case let item as [String: Any] in listings {
            guard let start = unixSeconds(item["start_timestamp"]),
                  let end = unixSeconds(item["stop_timestamp"]),
                  end > start, end > now,
                  end - start <= maxProgrammeLength || start <= now,
                  let rawTitle = item["title"] as? String else { continue }
            let title = String(decodeBase64Text(rawTitle).prefix(maxShortEPGTitleLength))
            guard !title.isEmpty, starts.insert(start).inserted else { continue }
            let description = (item["description"] as? String)
                .map { String(decodeBase64Text($0).prefix(maxShortEPGDescriptionLength)) }
            entries.append(EPGEntry(
                channelID: epgKey, title: title,
                description: description?.isEmpty == false ? description : nil,
                start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end)
            ))
        }
        return Array(entries.sorted { $0.start < $1.start }.prefix(maxShortEPGEntries))
    }

    /// Unix seconds between 2000 and 2100; milliseconds or junk are rejected.
    private static func unixSeconds(_ value: Any?) -> TimeInterval? {
        let seconds: Double?
        switch value {
        case let n as NSNumber: seconds = n.doubleValue
        case let s as String: seconds = Double(s.trimmingCharacters(in: .whitespaces))
        default: seconds = nil
        }
        guard let seconds, seconds.isFinite, seconds > 946_684_800, seconds < 4_102_444_800 else { return nil }
        return seconds
    }

    /// Xtream sends titles as base64 but some panels send plain text. Decode when
    /// the text is valid base64 whose bytes are clean UTF-8, else return it as
    /// received. (Android checks the *decoded* characters against a short
    /// allow-list, so quotes, % and + leave raw base64 on screen; don't copy that.)
    static func decodeBase64Text(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count % 4 == 0,
              let bytes = Data(base64Encoded: trimmed),
              let text = String(data: bytes, encoding: .utf8),
              !text.unicodeScalars.contains(where: {
                  $0 == "\u{FFFD}" || ($0.properties.generalCategory == .control && !"\n\r\t".unicodeScalars.contains($0))
              })
        else { return trimmed }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Full XMLTV EPG URL exposed by most Xtream Codes panels.
    public var xmltvURL: URL? {
        var components = URLComponents(url: host, resolvingAgainstBaseURL: false)
        components?.path = "/xmltv.php"
        components?.queryItems = [
            URLQueryItem(name: "username", value: username),
            URLQueryItem(name: "password", value: password),
        ]
        return components?.url
    }

    public var streamExtension: String = Constants.XtreamCodes.defaultStreamExtension

    public mutating func applyAuthFormats(_ response: AuthResponse) {
        if let formats = response.userInfo?.allowedOutputFormats, let first = formats.first {
            streamExtension = first
        }
    }

    public func streamURL(for streamID: Int, extension ext: String? = nil) -> URL? {
        let ext = ext ?? streamExtension
        var components = URLComponents(url: host, resolvingAgainstBaseURL: false)
        components?.path = "\(Constants.XtreamCodes.livePath)/\(username)/\(password)/\(streamID).\(ext)"
        return components?.url
    }

    // MARK: - Conversion

    public func convertToChannels(streams: [LiveStream], categories: [Category]) -> [Channel] {
        // 7 and "7" are the same category; a repeated ID must not crash. The last one wins, as on Android.
        let categoryMap = Dictionary(categories.map { ($0.categoryID, $0.categoryName) }) { _, last in last }

        return streams.compactMap { stream in
            guard let url = streamURL(for: stream.streamID) else { return nil }
            return Channel(
                id: String(stream.streamID),
                name: stream.name ?? "Unknown",
                streamURL: url,
                logoURL: stream.streamIcon.flatMap { URL(string: $0) },
                group: stream.categoryID.flatMap { categoryMap[$0] } ?? "Uncategorized",
                epgChannelID: stream.epgChannelID
            )
        }
    }

    // MARK: - Private

    private func fetch<T: Codable>(_ url: URL, attempt: Int = 1) async throws -> T {
        do {
            let (data, response) = try await session.data(from: url)

            if let httpResponse = response as? HTTPURLResponse,
               !(200...299).contains(httpResponse.statusCode) {
                if RetryOnServerError.shouldRetry(attempt: attempt, statusCode: httpResponse.statusCode) {
                    await RetryOnServerError.wait(retryDelay)
                    return try await fetch(url, attempt: 2)
                }
                throw APIError.serverError(statusCode: httpResponse.statusCode)
            }

            let decoder = JSONDecoder()
            return try decoder.decode(T.self, from: data)
        } catch let error as APIError {
            throw error
        } catch let error as DecodingError {
            // Retry once on decoding errors (server may have returned transient garbage).
            // Xtream-specific: Navidrome's fetch does not retry decode errors.
            if attempt == 1 {
                await RetryOnServerError.wait(retryDelay)
                return try await fetch(url, attempt: 2)
            }
            throw APIError.decodingError(error)
        } catch {
            throw APIError.networkError(error)
        }
    }
}

private extension KeyedDecodingContainer {
    /// Panels send the same field as text ("1") or as a number (1). Nil when it is missing or neither.
    func textOrNumber(_ key: Key) -> String? {
        if let text = try? decode(String.self, forKey: key) { return text }
        return (try? decode(Int.self, forKey: key)).map { String($0) }
    }
}
