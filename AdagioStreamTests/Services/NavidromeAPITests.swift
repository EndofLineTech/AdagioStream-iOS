import XCTest
@testable import AdagioStream

// MARK: - Test fixtures (inline JSON — avoids resource-path bundling complexity)

private enum Fixtures {
    static let pingOK = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """

    static let pingAuthFailed = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":40,"message":"Wrong username or password"}}}
        """

    static let pingFailed50 = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":50,"message":"Permission denied"}}}
        """

    static let smallPayload = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","greeting":"hello"}}
        """

    static let htmlGarbage = """
        <html><body>Not a Subsonic server</body></html>
        """
}

// MARK: - Helper Decodable for generic fetch test

/// A minimal Decodable whose keys live inside the `"subsonic-response"` object.
private struct GreetingPayload: Decodable {
    let status: String
    let version: String
    let greeting: String?
}

// MARK: - Test cases

final class NavidromeAPITests: XCTestCase {

    private var session: URLSession!
    private var api: NavidromeAPI!

    override func setUp() {
        super.setUp()
        MockURLProtocolHandler.reset()
        session = MockURLProtocolHandler.makeSession()
        api = NavidromeAPI(
            host: URL(string: "http://navidrome.example.com")!,
            username: "alice",
            password: "sesame",
            session: session,
            retryDelay: .zero
        )
    }

    override func tearDown() {
        MockURLProtocolHandler.reset()
        super.tearDown()
    }

    // MARK: - ping success

    func testPingSuccessDoesNotThrow() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Fixtures.pingOK)
        ]

        // Should return without throwing.
        try await api.ping()
    }

    // MARK: - ping auth failure (error code 40)

    func testPingAuthFailureThrowsAuthenticationFailed() async {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Fixtures.pingAuthFailed)
        ]

        do {
            try await api.ping()
            XCTFail("Expected authenticationFailed but ping() returned normally")
        } catch NavidromeAPI.APIError.authenticationFailed {
            // Expected — code 40 maps to .authenticationFailed
        } catch {
            XCTFail("Expected .authenticationFailed but got: \(error)")
        }
    }

    func testALoginInTheServersErrorTextIsHidden() async {
        let message = #"bad request http:\/\/h\/rest\/ping.view?u=alice&t=tok999&s=salt1"#
        MockURLProtocolHandler.responseQueue = [
            .init(json: #"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":0,"message":"\#(message)"}}}"#)
        ]
        do {
            try await api.ping()
            XCTFail("Expected .subsonicError but ping() returned normally")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Subsonic error 0: bad request http://h")
        }
    }

    /// Confirm the subsonicError case also surfaces code and message for non-auth failures.
    func testPingFailedCode50ThrowsSubsonicError() async {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Fixtures.pingFailed50)
        ]

        do {
            try await api.ping()
            XCTFail("Expected .subsonicError but ping() returned normally")
        } catch NavidromeAPI.APIError.subsonicError(let code, let message) {
            XCTAssertEqual(code, 50)
            XCTAssertEqual(message, "Permission denied")
        } catch {
            XCTFail("Expected .subsonicError but got: \(error)")
        }
    }

    // MARK: - Generic fetch decodes payload through envelope

    func testFetchDecodesPayloadThroughEnvelope() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Fixtures.smallPayload)
        ]

        let payload = try await api.fetch("greeting", params: [:], as: GreetingPayload.self)

        XCTAssertEqual(payload.status, "ok")
        XCTAssertEqual(payload.version, "1.16.1")
        XCTAssertEqual(payload.greeting, "hello")
    }

    // MARK: - HTTP 500 → retry once → .serverError(500)

    func testHTTP500RetriesOnceThenThrowsServerError() async {
        // Return 500 twice — first attempt + the one retry.
        MockURLProtocolHandler.responseQueue = [
            .init(json: "{}", statusCode: 500),
            .init(json: "{}", statusCode: 500),
        ]

        do {
            try await api.ping()
            XCTFail("Expected .serverError but ping() returned normally")
        } catch NavidromeAPI.APIError.serverError(let code) {
            XCTAssertEqual(code, 500)
            // Both responses should have been consumed (initial + 1 retry).
            XCTAssertEqual(MockURLProtocolHandler.capturedRequests.count, 2,
                           "Expected exactly 2 requests (original + 1 retry)")
        } catch {
            XCTFail("Expected .serverError(500) but got: \(error)")
        }
    }

    func testHTTP500FirstThen200ReturnsSuccess() async throws {
        // First attempt → 500; retry → 200 OK.
        MockURLProtocolHandler.responseQueue = [
            .init(json: "{}", statusCode: 500),
            .init(json: Fixtures.pingOK, statusCode: 200),
        ]

        try await api.ping()

        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.count, 2,
                       "Expected original request + 1 retry")
    }

    // MARK: - Playlist changes are sent as form POSTs (beads_mobilemusic-aihb)

    /// The parameters of a playlist change: a form-encoded POST body, with
    /// nothing (login included) in the URL. URLSession may resend a GET on its
    /// own when a reused connection drops; a resent remove-by-index would
    /// remove the next song.
    private func formItems(of request: URLRequest?, file: StaticString = #filePath, line: UInt = #line) -> [URLQueryItem] {
        XCTAssertEqual(request?.httpMethod, "POST", file: file, line: line)
        XCTAssertNil(request?.url?.query, "no parameters or login in the URL", file: file, line: line)
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Content-Type"),
                       "application/x-www-form-urlencoded", file: file, line: line)
        let body = String(decoding: request?.httpBody ?? Data(), as: UTF8.self)
        return body.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1).map {
                String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            }
            return URLQueryItem(name: parts[0], value: parts.count > 1 ? parts[1] : "")
        }
    }

    func testPlaylistNameWithFormCharactersSurvivesThePostBody() async throws {
        MockURLProtocolHandler.responseQueue = [.init(json: Fixtures.pingOK)]

        _ = try await api.createPlaylist(name: "Rock & Roll + Blues = 100%")

        let items = formItems(of: MockURLProtocolHandler.capturedRequests.first)
        XCTAssertEqual(items.first(where: { $0.name == "name" })?.value, "Rock & Roll + Blues = 100%")
    }

    // Navidrome before 0.51 and other Subsonic servers read only the URL: a
    // POSTed change comes back as error 10 (required parameter missing) and
    // changes nothing, so it is sent once more as a GET.
    private static let missingParameterJSON = """
    {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":10,"message":"Required parameter is missing: playlistId"}}}
    """

    private func assertFallsBackToGetOnce(_ call: () async throws -> Void, expecting param: String,
                                          file: StaticString = #filePath, line: UInt = #line) async throws {
        MockURLProtocolHandler.reset()
        MockURLProtocolHandler.responseQueue = [.init(json: Self.missingParameterJSON), .init(json: Fixtures.pingOK)]

        try await call()

        let requests = MockURLProtocolHandler.capturedRequests
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET"], file: file, line: line)
        let items = URLComponents(url: requests.last!.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertTrue(items.contains { $0.name == param }, "the GET carries the change", file: file, line: line)
        XCTAssertTrue(items.contains { $0.name == "u" }, "and the login", file: file, line: line)
    }

    func testUpdatePlaylistFallsBackToGetWhenTheServerIgnoresThePostBody() async throws {
        try await assertFallsBackToGetOnce({
            try await self.api.updatePlaylist(playlistId: "pl1", songIndexesToRemove: [1])
        }, expecting: "songIndexToRemove")
    }

    func testCreatePlaylistFallsBackToGetWhenTheServerIgnoresThePostBody() async throws {
        try await assertFallsBackToGetOnce({ _ = try await self.api.createPlaylist(name: "Mix") }, expecting: "name")
    }

    func testDeletePlaylistFallsBackToGetWhenTheServerIgnoresThePostBody() async throws {
        try await assertFallsBackToGetOnce({ try await self.api.deletePlaylist(id: "pl1") }, expecting: "id")
    }

    func testGetFallbackHappensOnlyOnce() async {
        MockURLProtocolHandler.responseQueue = [.init(json: Self.missingParameterJSON)]  // repeats
        do {
            try await api.updatePlaylist(playlistId: "pl1", songIndexesToRemove: [1])
            XCTFail("expected error 10")
        } catch NavidromeAPI.APIError.subsonicError(let code, _) {
            XCTAssertEqual(code, 10)
        } catch {
            XCTFail("expected .subsonicError(10), got \(error)")
        }
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.map(\.httpMethod), ["POST", "GET"])
    }

    func testOtherPostErrorsAreNotResentAsGet() async {
        let notFound = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":70,"message":"Not found"}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: notFound), .init(json: Fixtures.pingOK)]
        do {
            try await api.updatePlaylist(playlistId: "pl1", songIndexesToRemove: [1])
            XCTFail("expected error 70")
        } catch {}
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.count, 1)
    }

    // MARK: - Network errors never carry the login (beads_mobilemusic-ood1)

    func testUnreachableErrorKeepsNoRequestURL() async {
        // The mock fails like URLSession does: the failing URL, login
        // included, is in the URLError.
        MockURLProtocolHandler.responseQueue = [.init(data: Data(), statusCode: -1)]
        do {
            try await api.ping()
            XCTFail("expected .unreachable")
        } catch {
            guard case NavidromeAPI.APIError.unreachable = error else {
                return XCTFail("expected .unreachable, got \(error)")
            }
            let everything = String(reflecting: error)
            XCTAssertFalse(everything.contains("alice"), everything)
            XCTAssertFalse(everything.contains("navidrome.example.com"), everything)
        }
    }

    // MARK: - Playlist changes are never retried (beads_mobilemusic-aihb)

    // A 5xx can arrive after the server already made the change; a retried
    // remove-by-index would then remove the next song.
    private func assertNoRetryOn502(_ call: () async throws -> Void,
                                    file: StaticString = #filePath, line: UInt = #line) async {
        MockURLProtocolHandler.reset()
        MockURLProtocolHandler.responseQueue = [
            .init(json: "{}", statusCode: 502),
            .init(json: Fixtures.pingOK, statusCode: 200),
        ]
        do {
            try await call()
            XCTFail("expected .serverError(502)", file: file, line: line)
        } catch NavidromeAPI.APIError.serverError(let code) {
            XCTAssertEqual(code, 502, file: file, line: line)
        } catch {
            XCTFail("expected .serverError(502), got \(error)", file: file, line: line)
        }
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.count, 1, "no retry", file: file, line: line)
    }

    func testUpdatePlaylistIsNotRetriedOnServerError() async {
        await assertNoRetryOn502 { try await self.api.updatePlaylist(playlistId: "pl1", songIndexesToRemove: [1]) }
    }

    func testCreatePlaylistIsNotRetriedOnServerError() async {
        await assertNoRetryOn502 { _ = try await self.api.createPlaylist(name: "Mix", songIds: ["s1"]) }
    }

    func testDeletePlaylistIsNotRetriedOnServerError() async {
        await assertNoRetryOn502 { try await self.api.deletePlaylist(id: "pl1") }
    }

    // MARK: - Non-Subsonic body → .notSubsonicServer

    func testHTMLBodyThrowsNotSubsonicServer() async {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Fixtures.htmlGarbage, statusCode: 200)
        ]

        do {
            try await api.ping()
            XCTFail("Expected .notSubsonicServer but ping() returned normally")
        } catch NavidromeAPI.APIError.notSubsonicServer {
            // Expected
        } catch {
            XCTFail("Expected .notSubsonicServer but got: \(error)")
        }
    }

    func testValidJSONButNoSubsonicKeyThrowsNotSubsonicServer() async {
        MockURLProtocolHandler.responseQueue = [
            .init(json: #"{"message":"not subsonic","code":200}"#, statusCode: 200)
        ]

        do {
            try await api.ping()
            XCTFail("Expected .notSubsonicServer but ping() returned normally")
        } catch NavidromeAPI.APIError.notSubsonicServer {
            // Expected
        } catch {
            XCTFail("Expected .notSubsonicServer but got: \(error)")
        }
    }

    // MARK: - URL contains auth query params

    func testRequestURLContainsAllAuthQueryParams() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Fixtures.pingOK)
        ]

        try await api.ping()

        let captured = MockURLProtocolHandler.capturedRequests.first
        XCTAssertNotNil(captured, "Expected at least one captured request")

        let urlString = captured?.url?.absoluteString ?? ""
        let components = URLComponents(string: urlString)
        let items = components?.queryItems ?? []

        func queryValue(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value
        }

        XCTAssertEqual(queryValue("u"), "alice", "u= param must match username")
        XCTAssertNotNil(queryValue("t"), "t= (token) must be present")
        XCTAssertNotNil(queryValue("s"), "s= (salt) must be present")
        XCTAssertEqual(queryValue("c"), SubsonicAuth.clientName)
        XCTAssertEqual(queryValue("v"), SubsonicAuth.apiVersion)
        XCTAssertEqual(queryValue("f"), "json")
    }

    func testRequestURLContainsPingEndpointPath() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Fixtures.pingOK)
        ]

        try await api.ping()

        let path = MockURLProtocolHandler.capturedRequests.first?.url?.path
        XCTAssertEqual(path, "/rest/ping.view")
    }

    // MARK: - Password not in description / debugDescription

    func testPasswordAbsentFromDescription() {
        XCTAssertFalse(api.description.contains("sesame"),
                       "Password must not appear in description")
    }

    func testPasswordAbsentFromDebugDescription() {
        XCTAssertFalse(api.debugDescription.contains("sesame"),
                       "Password must not appear in debugDescription")
    }

    // MARK: - getArtists: flattens index buckets

    func testGetArtistsFlattensIndexBuckets() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","artists":{"index":[
            {"name":"A","artist":[{"id":"a1","name":"Adele","albumCount":3}]},
            {"name":"B","artist":[{"id":"b1","name":"Beatles","albumCount":13},{"id":"b2","name":"Blur","albumCount":7}]}
        ]}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let artists = try await api.getArtists()

        XCTAssertEqual(artists.count, 3)
        XCTAssertEqual(artists[0].id, "a1")
        XCTAssertEqual(artists[0].name, "Adele")
        XCTAssertEqual(artists[0].albumCount, 3)
        XCTAssertEqual(artists[1].id, "b1")
        XCTAssertEqual(artists[2].id, "b2")
        XCTAssertEqual(artists[2].name, "Blur")
    }

    func testGetArtistsEmptyIndexReturnsEmptyArray() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","artists":{"index":[]}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let artists = try await api.getArtists()
        XCTAssertTrue(artists.isEmpty)
    }

    func testGetArtistsBucketWithMissingArtistArrayDecodesToEmpty() async throws {
        // A bucket with no "artist" key at all — must not throw.
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","artists":{"index":[
            {"name":"#"}
        ]}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let artists = try await api.getArtists()
        XCTAssertTrue(artists.isEmpty)
    }

    // MARK: - getArtist: returns artist + albums

    func testGetArtistReturnsArtistAndAlbums() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","artist":{
            "id":"ar1","name":"Radiohead","albumCount":9,"coverArt":"art-ar1",
            "album":[
                {"id":"al1","artistId":"ar1","name":"OK Computer","songCount":12,"year":1997},
                {"id":"al2","artistId":"ar1","name":"Kid A","songCount":10,"year":2000}
            ]
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let (artist, albums) = try await api.getArtist(id: "ar1")

        XCTAssertEqual(artist.id, "ar1")
        XCTAssertEqual(artist.name, "Radiohead")
        XCTAssertEqual(artist.albumCount, 9)
        XCTAssertEqual(artist.coverArt, "art-ar1")
        XCTAssertEqual(albums.count, 2)
        XCTAssertEqual(albums[0].id, "al1")
        XCTAssertEqual(albums[0].title, "OK Computer")
        XCTAssertEqual(albums[0].trackCount, 12)
        XCTAssertEqual(albums[0].year, 1997)
        XCTAssertEqual(albums[1].id, "al2")
    }

    func testGetArtistWithNoAlbumsKeyDecodesToEmptyAlbums() async throws {
        // "album" key absent — must not throw; returns []
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","artist":{
            "id":"ar2","name":"Solo Artist"
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let (artist, albums) = try await api.getArtist(id: "ar2")
        XCTAssertEqual(artist.id, "ar2")
        XCTAssertTrue(albums.isEmpty)
    }

    // MARK: - getAlbum: returns album + tracks with correct track numbers

    func testGetAlbumReturnsSongsWithTrackNumbers() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","album":{
            "id":"al1","artistId":"ar1","title":"OK Computer","songCount":3,"year":1997,
            "song":[
                {"id":"t1","albumId":"al1","artistId":"ar1","title":"Airbag","track":1,"duration":228},
                {"id":"t2","albumId":"al1","artistId":"ar1","title":"Paranoid Android","track":2,"duration":387},
                {"id":"t3","albumId":"al1","artistId":"ar1","title":"Subterranean Homesick Alien","track":3,"duration":271}
            ]
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let (album, tracks) = try await api.getAlbum(id: "al1")

        XCTAssertEqual(album.id, "al1")
        XCTAssertEqual(album.title, "OK Computer")
        XCTAssertEqual(album.artistId, "ar1")
        XCTAssertEqual(tracks.count, 3)
        XCTAssertEqual(tracks[0].id, "t1")
        XCTAssertEqual(tracks[0].trackNumber, 1)
        XCTAssertEqual(tracks[0].duration, 228)
        XCTAssertEqual(tracks[1].trackNumber, 2)
        XCTAssertEqual(tracks[1].title, "Paranoid Android")
        XCTAssertEqual(tracks[2].trackNumber, 3)
    }

    func testGetAlbumWithNoSongKeyDecodesToEmptyTracks() async throws {
        // "song" key absent — must not throw
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","album":{
            "id":"al9","artistId":"ar9","title":"Empty Album"
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let (album, tracks) = try await api.getAlbum(id: "al9")
        XCTAssertEqual(album.id, "al9")
        XCTAssertTrue(tracks.isEmpty)
    }

    // MARK: - getAlbumList2: maps to [Album]

    func testGetAlbumList2MapsAlbums() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","albumList2":{
            "album":[
                {"id":"al1","artistId":"ar1","name":"Album One","songCount":8,"year":2020},
                {"id":"al2","artistId":"ar2","name":"Album Two","songCount":12,"year":2021}
            ]
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let albums = try await api.getAlbumList2(type: .newest, size: 2, offset: 0)

        XCTAssertEqual(albums.count, 2)
        XCTAssertEqual(albums[0].id, "al1")
        XCTAssertEqual(albums[0].title, "Album One")
        XCTAssertEqual(albums[0].trackCount, 8)
        XCTAssertEqual(albums[1].id, "al2")
        XCTAssertEqual(albums[1].title, "Album Two")
        XCTAssertEqual(albums[1].year, 2021)
    }

    func testGetAlbumList2MissingAlbumKeyDecodesToEmpty() async throws {
        // "album" key absent in albumList2 wrapper — must not throw
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","albumList2":{}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let albums = try await api.getAlbumList2(type: .random)
        XCTAssertTrue(albums.isEmpty)
    }

    func testGetAlbumList2RequestURLContainsTypeAndSize() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","albumList2":{"album":[]}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        _ = try await api.getAlbumList2(type: .alphabeticalByName, size: 25, offset: 50)

        let captured = MockURLProtocolHandler.capturedRequests.first
        let items = URLComponents(string: captured?.url?.absoluteString ?? "")?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("type"), "alphabeticalByName")
        XCTAssertEqual(q("size"), "25")
        XCTAssertEqual(q("offset"), "50")
    }

    // MARK: - getGenres: maps value → name

    func testGetGenresMapsValueToName() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","genres":{
            "genre":[
                {"value":"Rock","songCount":42,"albumCount":8},
                {"value":"Jazz","songCount":17,"albumCount":3}
            ]
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let genres = try await api.getGenres()

        XCTAssertEqual(genres.count, 2)
        XCTAssertEqual(genres[0].name, "Rock")
        XCTAssertEqual(genres[0].songCount, 42)
        XCTAssertEqual(genres[0].albumCount, 8)
        XCTAssertEqual(genres[1].name, "Jazz")
        XCTAssertEqual(genres[1].songCount, 17)
    }

    func testGetGenresMissingGenreKeyDecodesToEmpty() async throws {
        // "genre" array absent — must not throw
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","genres":{}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let genres = try await api.getGenres()
        XCTAssertTrue(genres.isEmpty)
    }

    func testGetArtistsUpdatedAtIsPopulated() async throws {
        let before = Int(Date().timeIntervalSince1970)
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","artists":{"index":[
            {"name":"A","artist":[{"id":"a1","name":"Artist One","albumCount":1}]}
        ]}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let artists = try await api.getArtists()
        let after = Int(Date().timeIntervalSince1970)

        XCTAssertFalse(artists.isEmpty)
        let updatedAt = artists[0].updatedAt
        XCTAssertGreaterThanOrEqual(updatedAt, before, "updatedAt must be >= time before call")
        XCTAssertLessThanOrEqual(updatedAt, after,   "updatedAt must be <= time after call")
    }

    // MARK: - streamURL (d6q.2)

    func testStreamURLBuildsCorrectPath() {
        let url = api.streamURL(trackID: "trk-99")
        XCTAssertNotNil(url, "streamURL must return a non-nil URL")
        XCTAssertEqual(url?.path, "/rest/stream.view")
    }

    func testStreamURLContainsTrackID() {
        let url = api.streamURL(trackID: "trk-abc")
        let items = URLComponents(string: url?.absoluteString ?? "")?.queryItems ?? []
        let idParam = items.first(where: { $0.name == "id" })?.value
        XCTAssertEqual(idParam, "trk-abc")
    }

    func testStreamURLContainsAllAuthQueryParams() {
        let url = api.streamURL(trackID: "trk-1")
        let items = URLComponents(string: url?.absoluteString ?? "")?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"), "token must be present")
        XCTAssertNotNil(q("s"), "salt must be present")
        XCTAssertEqual(q("c"), SubsonicAuth.clientName)
        XCTAssertEqual(q("v"), SubsonicAuth.apiVersion)
        XCTAssertEqual(q("f"), "json")
    }

    func testStreamURLIncludesMaxBitRateWhenProvided() {
        let url = api.streamURL(trackID: "trk-1", maxBitRate: 320)
        let items = URLComponents(string: url?.absoluteString ?? "")?.queryItems ?? []
        let maxBR = items.first(where: { $0.name == "maxBitRate" })?.value
        XCTAssertEqual(maxBR, "320")
    }

    func testStreamURLOmitsMaxBitRateWhenNil() {
        let url = api.streamURL(trackID: "trk-1", maxBitRate: nil)
        let items = URLComponents(string: url?.absoluteString ?? "")?.queryItems ?? []
        let maxBR = items.first(where: { $0.name == "maxBitRate" })?.value
        XCTAssertNil(maxBR, "maxBitRate must be absent when not specified")
    }

    func testStreamURLIncludesFormatWhenProvided() {
        let url = api.streamURL(trackID: "trk-1", format: "mp3")
        let items = URLComponents(string: url?.absoluteString ?? "")?.queryItems ?? []
        let fmt = items.first(where: { $0.name == "format" })?.value
        XCTAssertEqual(fmt, "mp3")
    }

    func testStreamURLOmitsFormatWhenNil() {
        let url = api.streamURL(trackID: "trk-1", format: nil)
        let items = URLComponents(string: url?.absoluteString ?? "")?.queryItems ?? []
        let fmt = items.first(where: { $0.name == "format" })?.value
        XCTAssertNil(fmt, "format must be absent when not specified")
    }

    func testStreamURLHostIsPreserved() {
        let url = api.streamURL(trackID: "trk-1")
        XCTAssertEqual(url?.host, "navidrome.example.com")
    }

    // MARK: - coverArtURL (d6q.2)

    func testCoverArtURLBuildsCorrectPath() {
        let url = api.coverArtURL(id: "art-42")
        XCTAssertNotNil(url, "coverArtURL must return a non-nil URL")
        XCTAssertEqual(url?.path, "/rest/getCoverArt.view")
    }

    func testCoverArtURLContainsCoverArtID() {
        let url = api.coverArtURL(id: "art-42")
        let items = URLComponents(string: url?.absoluteString ?? "")?.queryItems ?? []
        let idParam = items.first(where: { $0.name == "id" })?.value
        XCTAssertEqual(idParam, "art-42")
    }

    func testCoverArtURLContainsAuthParams() {
        let url = api.coverArtURL(id: "art-1")
        let items = URLComponents(string: url?.absoluteString ?? "")?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"))
        XCTAssertNotNil(q("s"))
        XCTAssertEqual(q("c"), SubsonicAuth.clientName)
    }

    func testCoverArtURLIncludesSizeWhenProvided() {
        let url = api.coverArtURL(id: "art-1", size: 300)
        let items = URLComponents(string: url?.absoluteString ?? "")?.queryItems ?? []
        let size = items.first(where: { $0.name == "size" })?.value
        XCTAssertEqual(size, "300")
    }

    func testCoverArtURLOmitsSizeWhenNil() {
        let url = api.coverArtURL(id: "art-1", size: nil)
        let items = URLComponents(string: url?.absoluteString ?? "")?.queryItems ?? []
        let size = items.first(where: { $0.name == "size" })?.value
        XCTAssertNil(size, "size must be absent when not specified")
    }

    // MARK: - getPlaylists

    func testGetPlaylistsDecodesListWithCorrectFields() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlists":{
            "playlist":[
                {"id":"pl1","name":"Chill Mix","songCount":12,"duration":3600,"owner":"alice","public":true,"coverArt":"cover-pl1"},
                {"id":"pl2","name":"Work Focus","songCount":8,"duration":2400,"owner":"alice","public":false}
            ]
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let playlists = try await api.getPlaylists()

        XCTAssertEqual(playlists.count, 2)
        XCTAssertEqual(playlists[0].id, "pl1")
        XCTAssertEqual(playlists[0].name, "Chill Mix")
        XCTAssertEqual(playlists[0].songCount, 12)
        XCTAssertEqual(playlists[0].duration, 3600)
        XCTAssertEqual(playlists[0].owner, "alice")
        XCTAssertEqual(playlists[0].public, true)
        XCTAssertEqual(playlists[0].coverArt, "cover-pl1")
        XCTAssertEqual(playlists[1].id, "pl2")
        XCTAssertEqual(playlists[1].name, "Work Focus")
        XCTAssertEqual(playlists[1].songCount, 8)
        XCTAssertEqual(playlists[1].duration, 2400)
        XCTAssertEqual(playlists[1].public, false)
    }

    func testGetPlaylistsMissingPlaylistArrayDecodesToEmpty() async throws {
        // "playlist" key absent — user has no playlists; must not throw.
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlists":{}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let playlists = try await api.getPlaylists()
        XCTAssertTrue(playlists.isEmpty)
    }

    func testGetPlaylistsEmptyPlaylistArrayDecodesToEmpty() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlists":{"playlist":[]}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let playlists = try await api.getPlaylists()
        XCTAssertTrue(playlists.isEmpty)
    }

    func testGetPlaylistsRequestURLContainsCorrectPathAndAuth() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlists":{"playlist":[]}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        _ = try await api.getPlaylists()

        let captured = MockURLProtocolHandler.capturedRequests.first
        XCTAssertNotNil(captured)
        XCTAssertEqual(captured?.url?.path, "/rest/getPlaylists.view")

        let items = URLComponents(string: captured?.url?.absoluteString ?? "")?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"), "token must be present")
        XCTAssertNotNil(q("s"), "salt must be present")
        XCTAssertEqual(q("c"), SubsonicAuth.clientName)
        XCTAssertEqual(q("v"), SubsonicAuth.apiVersion)
        XCTAssertEqual(q("f"), "json")
    }

    // MARK: - getPlaylist

    func testGetPlaylistReturnsPlaylistMetaAndTracks() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{
            "id":"pl1","name":"Chill Mix","songCount":2,"duration":610,
            "owner":"alice","public":true,
            "entry":[
                {"id":"t1","albumId":"al1","artistId":"ar1","title":"Airbag","track":1,"duration":228},
                {"id":"t2","albumId":"al1","artistId":"ar1","title":"Paranoid Android","track":2,"duration":382}
            ]
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let (playlist, tracks) = try await api.getPlaylist(id: "pl1")

        XCTAssertEqual(playlist.id, "pl1")
        XCTAssertEqual(playlist.name, "Chill Mix")
        XCTAssertEqual(playlist.songCount, 2)
        XCTAssertEqual(playlist.duration, 610)
        XCTAssertEqual(playlist.owner, "alice")
        XCTAssertEqual(playlist.public, true)

        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(tracks[0].id, "t1")
        XCTAssertEqual(tracks[0].title, "Airbag")
        XCTAssertEqual(tracks[0].trackNumber, 1)
        XCTAssertEqual(tracks[0].duration, 228)
        XCTAssertEqual(tracks[1].id, "t2")
        XCTAssertEqual(tracks[1].title, "Paranoid Android")
        XCTAssertEqual(tracks[1].trackNumber, 2)
    }

    /// beads_mobilemusic-jz3d: the remove check needs Navidrome's version.
    func testGetPlaylistReadsNavidromeVersionFromTheEnvelope() async throws {
        let cases: [(envelope: String, expected: String?)] = [
            (#""type":"navidrome","serverVersion":"0.64.2 (abc)","#, "0.64.2 (abc)"),
            (#""type":"navidrome","#, ""),           // Navidrome without a version: unreadable, so old
            (#""type":"gonic","serverVersion":"0.16","#, nil),
            ("", nil),
        ]
        for (envelope, expected) in cases {
            MockURLProtocolHandler.responseQueue = [.init(json: """
            {"subsonic-response":{"status":"ok","version":"1.16.1",\(envelope)"playlist":{
                "id":"pl1","name":"Mix","songCount":0,"duration":0
            }}}
            """)]
            let (playlist, _) = try await api.getPlaylist(id: "pl1")
            XCTAssertEqual(playlist.navidromeVersion, expected, envelope)
        }
    }

    func testGetPlaylistMissingEntryArrayDecodesToEmptyTracks() async throws {
        // Empty playlist — "entry" key absent; must not throw.
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{
            "id":"pl9","name":"Empty","songCount":0,"duration":0
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let (playlist, tracks) = try await api.getPlaylist(id: "pl9")
        XCTAssertEqual(playlist.id, "pl9")
        XCTAssertTrue(tracks.isEmpty)
    }

    func testGetPlaylistEmptyEntryArrayDecodesToEmptyTracks() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{
            "id":"pl8","name":"Also Empty","songCount":0,"duration":0,"entry":[]
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let (_, tracks) = try await api.getPlaylist(id: "pl8")
        XCTAssertTrue(tracks.isEmpty)
    }

    func testGetPlaylistRequestURLContainsIdAndAuth() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{
            "id":"pl5","name":"Test","songCount":0,"duration":0
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        _ = try await api.getPlaylist(id: "pl5")

        let captured = MockURLProtocolHandler.capturedRequests.first
        XCTAssertNotNil(captured)
        XCTAssertEqual(captured?.url?.path, "/rest/getPlaylist.view")

        let items = URLComponents(string: captured?.url?.absoluteString ?? "")?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("id"), "pl5", "id= param must match the requested playlist ID")
        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"), "token must be present")
        XCTAssertNotNil(q("s"), "salt must be present")
        XCTAssertEqual(q("c"), SubsonicAuth.clientName)
        XCTAssertEqual(q("v"), SubsonicAuth.apiVersion)
        XCTAssertEqual(q("f"), "json")
    }

    func testGetPlaylistTracksUpdatedAtIsPopulated() async throws {
        let before = Int(Date().timeIntervalSince1970)
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{
            "id":"pl1","name":"Mix","songCount":1,"duration":228,
            "entry":[{"id":"t1","albumId":"al1","artistId":"ar1","title":"Track One"}]
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let (_, tracks) = try await api.getPlaylist(id: "pl1")
        let after = Int(Date().timeIntervalSince1970)

        XCTAssertFalse(tracks.isEmpty)
        let updatedAt = tracks[0].updatedAt
        XCTAssertGreaterThanOrEqual(updatedAt, before, "updatedAt must be >= time before call")
        XCTAssertLessThanOrEqual(updatedAt, after,     "updatedAt must be <= time after call")
    }

    // MARK: - invalidURL guard

    func testFetchWithEmptyEndpointStillBuildsValidURL() async throws {
        // An empty endpoint produces "/rest/.view" which is still a valid URL.
        // The server would 404 but the URL construction itself should not throw .invalidURL.
        // We just verify buildURL doesn't return nil for an empty string.
        MockURLProtocolHandler.responseQueue = [
            .init(json: Fixtures.pingOK)
        ]
        // This may throw something else (notSubsonicServer, serverError) but NOT invalidURL.
        do {
            _ = try await api.fetch("", params: [:], as: GreetingPayload.self)
        } catch NavidromeAPI.APIError.invalidURL {
            XCTFail("Empty endpoint must not cause .invalidURL — URL construction should still succeed")
        } catch {
            // Any other error is acceptable here.
        }
    }

    // MARK: - createPlaylist (msl.3)

    /// URL must contain the correct endpoint path, the name param, and auth items.
    func testCreatePlaylistURLContainsNameAndAuth() async throws {
        // Some servers return the new playlist in the response.
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{
            "id":"pl-new","name":"My Mix","songCount":0,"duration":0
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        _ = try await api.createPlaylist(name: "My Mix")

        let captured = MockURLProtocolHandler.capturedRequests.first
        XCTAssertNotNil(captured)
        XCTAssertEqual(captured?.url?.path, "/rest/createPlaylist.view")

        let items = formItems(of: captured)
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("name"), "My Mix")
        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"), "token must be present")
        XCTAssertNotNil(q("s"), "salt must be present")
        XCTAssertEqual(q("c"), SubsonicAuth.clientName)
        XCTAssertEqual(q("v"), SubsonicAuth.apiVersion)
        XCTAssertEqual(q("f"), "json")
    }

    /// Repeated `songId=` params must all appear in the URL.
    func testCreatePlaylistURLContainsRepeatedSongIdParams() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        _ = try await api.createPlaylist(name: "Mix", songIds: ["s1", "s2", "s3"])

        let captured = MockURLProtocolHandler.capturedRequests.first
        let items = formItems(of: captured)
        let songIds = items.filter { $0.name == "songId" }.compactMap { $0.value }

        XCTAssertEqual(songIds.sorted(), ["s1", "s2", "s3"])
    }

    /// Status-ok with NO playlist payload must return nil (not throw).
    func testCreatePlaylistStatusOkEmptyPayloadReturnsNil() async throws {
        // Server returns status-only ok with no "playlist" key — must succeed.
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let result = try await api.createPlaylist(name: "Empty OK")
        XCTAssertNil(result, "status-ok with no playlist payload must return nil, not throw")
    }

    /// Status-ok WITH a playlist payload must return the playlist.
    func testCreatePlaylistStatusOkWithPayloadReturnsPlaylist() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{
            "id":"pl-99","name":"Returned","songCount":2,"duration":400
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let result = try await api.createPlaylist(name: "Returned")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.id, "pl-99")
        XCTAssertEqual(result?.name, "Returned")
        XCTAssertEqual(result?.songCount, 2)
    }

    /// Status-failed must throw (not silently succeed).
    func testCreatePlaylistStatusFailedThrows() async {
        let json = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":50,"message":"Permission denied"}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        do {
            _ = try await api.createPlaylist(name: "Bad")
            XCTFail("Expected a throw on status=failed")
        } catch NavidromeAPI.APIError.subsonicError(let code, _) {
            XCTAssertEqual(code, 50)
        } catch {
            XCTFail("Expected .subsonicError but got: \(error)")
        }
    }

    // MARK: - updatePlaylist (msl.3)

    /// URL must contain playlistId, all optional fields, repeated add/remove params, and auth.
    func testUpdatePlaylistURLContainsAllParams() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        try await api.updatePlaylist(
            playlistId: "pl-1",
            name: "New Name",
            comment: "Great mix",
            public: true,
            songIdsToAdd: ["s10", "s11"],
            songIndexesToRemove: [0, 2]
        )

        let captured = MockURLProtocolHandler.capturedRequests.first
        XCTAssertNotNil(captured)
        XCTAssertEqual(captured?.url?.path, "/rest/updatePlaylist.view")

        let items = formItems(of: captured)
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
        func all(_ name: String) -> [String] { items.filter { $0.name == name }.compactMap { $0.value } }

        XCTAssertEqual(q("playlistId"), "pl-1")
        XCTAssertEqual(q("name"),    "New Name")
        XCTAssertEqual(q("comment"), "Great mix")
        XCTAssertEqual(q("public"),  "true")

        XCTAssertEqual(all("songIdToAdd").sorted(),       ["s10", "s11"])
        XCTAssertEqual(all("songIndexToRemove").sorted(), ["0", "2"])

        // Auth
        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"))
        XCTAssertNotNil(q("s"))
        XCTAssertEqual(q("c"), SubsonicAuth.clientName)
        XCTAssertEqual(q("v"), SubsonicAuth.apiVersion)
        XCTAssertEqual(q("f"), "json")
    }

    /// Optional params omitted when nil — only playlistId must appear.
    func testUpdatePlaylistOmitsNilOptionalParams() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        try await api.updatePlaylist(playlistId: "pl-2")

        let captured = MockURLProtocolHandler.capturedRequests.first
        let items = formItems(of: captured)
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("playlistId"), "pl-2")
        XCTAssertNil(q("name"),    "name must be absent when not provided")
        XCTAssertNil(q("comment"), "comment must be absent when not provided")
        XCTAssertNil(q("public"),  "public must be absent when not provided")
        XCTAssertTrue(items.filter { $0.name == "songIdToAdd" }.isEmpty)
        XCTAssertTrue(items.filter { $0.name == "songIndexToRemove" }.isEmpty)
    }

    /// Status-ok (empty body) = success, no throw.
    func testUpdatePlaylistStatusOkEmptyBodySucceeds() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        // Must not throw.
        try await api.updatePlaylist(playlistId: "pl-3", name: "Updated")
    }

    /// Status-failed must throw.
    func testUpdatePlaylistStatusFailedThrows() async {
        let json = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":70,"message":"Not found"}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        do {
            try await api.updatePlaylist(playlistId: "bad-id")
            XCTFail("Expected throw on status=failed")
        } catch NavidromeAPI.APIError.subsonicError(let code, _) {
            XCTAssertEqual(code, 70)
        } catch {
            XCTFail("Expected .subsonicError but got: \(error)")
        }
    }

    // MARK: - deletePlaylist (msl.3)

    /// URL must contain the id param and auth.
    func testDeletePlaylistURLContainsIdAndAuth() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        try await api.deletePlaylist(id: "pl-del")

        let captured = MockURLProtocolHandler.capturedRequests.first
        XCTAssertNotNil(captured)
        XCTAssertEqual(captured?.url?.path, "/rest/deletePlaylist.view")

        let items = formItems(of: captured)
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("id"), "pl-del")
        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"))
        XCTAssertNotNil(q("s"))
        XCTAssertEqual(q("c"), SubsonicAuth.clientName)
        XCTAssertEqual(q("v"), SubsonicAuth.apiVersion)
        XCTAssertEqual(q("f"), "json")
    }

    /// Status-ok (empty body) = success.
    func testDeletePlaylistStatusOkSucceeds() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        // Must not throw.
        try await api.deletePlaylist(id: "pl-x")
    }

    /// Status-failed must throw.
    func testDeletePlaylistStatusFailedThrows() async {
        let json = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":70,"message":"Not found"}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        do {
            try await api.deletePlaylist(id: "nonexistent")
            XCTFail("Expected throw on status=failed")
        } catch NavidromeAPI.APIError.subsonicError(let code, _) {
            XCTAssertEqual(code, 70)
        } catch {
            XCTFail("Expected .subsonicError but got: \(error)")
        }
    }

    // MARK: - star / unstar / setRating (65x.2)

    /// star.view: URL must contain the correct path, id param, and auth.
    func testStarURLContainsIdAndAuth() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        try await api.star(id: "track-42", kind: .song)

        let captured = MockURLProtocolHandler.capturedRequests.first
        XCTAssertNotNil(captured)
        XCTAssertEqual(captured?.url?.path, "/rest/star.view")

        let items = URLComponents(string: captured?.url?.absoluteString ?? "")?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("id"), "track-42")
        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"), "token must be present")
        XCTAssertNotNil(q("s"), "salt must be present")
        XCTAssertEqual(q("c"), SubsonicAuth.clientName)
        XCTAssertEqual(q("v"), SubsonicAuth.apiVersion)
        XCTAssertEqual(q("f"), "json")
    }

    /// star.view: status=ok → success (no throw).
    func testStarStatusOkSucceeds() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]
        // Must not throw.
        try await api.star(id: "trk-1", kind: .song)
    }

    /// star.view: status=failed → throws mapped APIError.
    func testStarStatusFailedThrows() async {
        let json = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":70,"message":"Not found"}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        do {
            try await api.star(id: "bad-id", kind: .song)
            XCTFail("Expected throw on status=failed")
        } catch NavidromeAPI.APIError.subsonicError(let code, _) {
            XCTAssertEqual(code, 70)
        } catch {
            XCTFail("Expected .subsonicError but got: \(error)")
        }
    }

    /// unstar.view: URL must contain the correct path, id param, and auth.
    func testUnstarURLContainsIdAndAuth() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        try await api.unstar(id: "album-99", kind: .album)

        let captured = MockURLProtocolHandler.capturedRequests.first
        XCTAssertNotNil(captured)
        XCTAssertEqual(captured?.url?.path, "/rest/unstar.view")

        let items = URLComponents(string: captured?.url?.absoluteString ?? "")?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("albumId"), "album-99")
        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"))
        XCTAssertNotNil(q("s"))
        XCTAssertEqual(q("c"), SubsonicAuth.clientName)
        XCTAssertEqual(q("v"), SubsonicAuth.apiVersion)
        XCTAssertEqual(q("f"), "json")
    }

    /// unstar.view: status=ok → success (no throw).
    func testUnstarStatusOkSucceeds() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]
        try await api.unstar(id: "trk-1", kind: .song)
    }

    /// unstar.view: status=failed → throws.
    func testUnstarStatusFailedThrows() async {
        let json = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":70,"message":"Not found"}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        do {
            try await api.unstar(id: "bad-id", kind: .song)
            XCTFail("Expected throw on status=failed")
        } catch NavidromeAPI.APIError.subsonicError(let code, _) {
            XCTAssertEqual(code, 70)
        } catch {
            XCTFail("Expected .subsonicError but got: \(error)")
        }
    }

    /// setRating.view: URL must contain id, rating, and auth params.
    func testSetRatingURLContainsIdRatingAndAuth() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        try await api.setRating(id: "song-7", rating: 4)

        let captured = MockURLProtocolHandler.capturedRequests.first
        XCTAssertNotNil(captured)
        XCTAssertEqual(captured?.url?.path, "/rest/setRating.view")

        let items = URLComponents(string: captured?.url?.absoluteString ?? "")?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("id"),     "song-7")
        XCTAssertEqual(q("rating"), "4")
        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"))
        XCTAssertNotNil(q("s"))
        XCTAssertEqual(q("c"), SubsonicAuth.clientName)
        XCTAssertEqual(q("v"), SubsonicAuth.apiVersion)
        XCTAssertEqual(q("f"), "json")
    }

    /// setRating.view: rating=0 clears the rating (still sends 0, not absent).
    func testSetRatingZeroSendsZeroParam() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        try await api.setRating(id: "song-8", rating: 0)

        let captured = MockURLProtocolHandler.capturedRequests.first
        let items = URLComponents(string: captured?.url?.absoluteString ?? "")?.queryItems ?? []
        let ratingParam = items.first(where: { $0.name == "rating" })?.value
        XCTAssertEqual(ratingParam, "0", "rating=0 must be sent to clear the rating")
    }

    /// setRating.view: rating is clamped to 0–5 (values > 5 become 5, < 0 become 0).
    func testSetRatingClampsAboveMaxToFive() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        try await api.setRating(id: "song-9", rating: 99)

        let captured = MockURLProtocolHandler.capturedRequests.first
        let items = URLComponents(string: captured?.url?.absoluteString ?? "")?.queryItems ?? []
        let ratingParam = items.first(where: { $0.name == "rating" })?.value
        XCTAssertEqual(ratingParam, "5", "rating must be clamped to 5 max")
    }

    /// setRating.view: status=ok → success (no throw).
    func testSetRatingStatusOkSucceeds() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]
        try await api.setRating(id: "trk-1", rating: 3)
    }

    /// setRating.view: status=failed → throws.
    func testSetRatingStatusFailedThrows() async {
        let json = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":70,"message":"Not found"}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        do {
            try await api.setRating(id: "bad-id", rating: 3)
            XCTFail("Expected throw on status=failed")
        } catch NavidromeAPI.APIError.subsonicError(let code, _) {
            XCTAssertEqual(code, 70)
        } catch {
            XCTFail("Expected .subsonicError but got: \(error)")
        }
    }

    // MARK: - DTO starred / userRating decoding (65x.2)

    /// SubsonicTrackDTO: starred=true when the `starred` date-string field is present.
    func testTrackDTOStarredTrueWhenStarredFieldPresent() throws {
        let json = Data("""
        {"id":"t1","albumId":"al1","artistId":"ar1","title":"Track One","starred":"2024-01-15T12:00:00"}
        """.utf8)
        let dto = try JSONDecoder().decode(SubsonicTrackDTO.self, from: json)
        XCTAssertTrue(dto.starred, "starred must be true when the 'starred' field is present")
    }

    /// SubsonicTrackDTO: starred=false when the `starred` field is absent.
    func testTrackDTOStarredFalseWhenStarredFieldAbsent() throws {
        let json = Data("""
        {"id":"t2","albumId":"al1","artistId":"ar1","title":"Track Two"}
        """.utf8)
        let dto = try JSONDecoder().decode(SubsonicTrackDTO.self, from: json)
        XCTAssertFalse(dto.starred, "starred must be false when the 'starred' field is absent")
    }

    /// SubsonicTrackDTO: userRating is parsed when present.
    func testTrackDTOUserRatingParsedWhenPresent() throws {
        let json = Data("""
        {"id":"t3","albumId":"al1","artistId":"ar1","title":"Track Three","userRating":4}
        """.utf8)
        let dto = try JSONDecoder().decode(SubsonicTrackDTO.self, from: json)
        XCTAssertEqual(dto.userRating, 4)
    }

    /// SubsonicTrackDTO: userRating is nil when absent.
    func testTrackDTOUserRatingNilWhenAbsent() throws {
        let json = Data("""
        {"id":"t4","albumId":"al1","artistId":"ar1","title":"Track Four"}
        """.utf8)
        let dto = try JSONDecoder().decode(SubsonicTrackDTO.self, from: json)
        XCTAssertNil(dto.userRating, "userRating must be nil when absent")
    }

    /// SubsonicAlbumDTO: starred=true when field present; userRating parsed.
    func testAlbumDTOStarredAndRatingDecoding() throws {
        let json = Data("""
        {"id":"al1","artistId":"ar1","name":"Album","starred":"2024-06-01T00:00:00","userRating":3}
        """.utf8)
        let dto = try JSONDecoder().decode(SubsonicAlbumDTO.self, from: json)
        XCTAssertTrue(dto.starred)
        XCTAssertEqual(dto.userRating, 3)
    }

    /// SubsonicAlbumDTO: starred=false when field absent; userRating nil.
    func testAlbumDTOStarredFalseAndRatingNilWhenAbsent() throws {
        let json = Data("""
        {"id":"al2","artistId":"ar2","name":"Another Album"}
        """.utf8)
        let dto = try JSONDecoder().decode(SubsonicAlbumDTO.self, from: json)
        XCTAssertFalse(dto.starred)
        XCTAssertNil(dto.userRating)
    }

    /// SubsonicArtistDTO: starred=true when field present.
    func testArtistDTOStarredTrueWhenPresent() throws {
        let json = Data("""
        {"id":"ar1","name":"Radiohead","albumCount":9,"starred":"2024-01-01T00:00:00"}
        """.utf8)
        let dto = try JSONDecoder().decode(SubsonicArtistDTO.self, from: json)
        XCTAssertTrue(dto.starred)
    }

    /// SubsonicArtistDTO: starred=false when field absent.
    func testArtistDTOStarredFalseWhenAbsent() throws {
        let json = Data("""
        {"id":"ar2","name":"Blur","albumCount":7}
        """.utf8)
        let dto = try JSONDecoder().decode(SubsonicArtistDTO.self, from: json)
        XCTAssertFalse(dto.starred)
    }

    /// getAlbum: track-level starred/userRating come through in getAlbumWithStarState.
    func testGetAlbumWithStarStateReturnsTrackStarStates() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","album":{
            "id":"al1","artistId":"ar1","title":"OK Computer","songCount":2,"year":1997,
            "starred":"2024-03-01T00:00:00","userRating":5,
            "song":[
                {"id":"t1","albumId":"al1","artistId":"ar1","title":"Airbag","track":1,"duration":228,"starred":"2024-01-01T00:00:00","userRating":4},
                {"id":"t2","albumId":"al1","artistId":"ar1","title":"Paranoid Android","track":2,"duration":387}
            ]
        }}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let result = try await api.getAlbumWithStarState(id: "al1")

        // Album star state
        XCTAssertTrue(result.albumStarState.starred, "Album must be starred")
        XCTAssertEqual(result.albumStarState.userRating, 5)

        // Track t1: starred, rating 4
        let t1State = result.trackStarStates["t1"]
        XCTAssertNotNil(t1State)
        XCTAssertTrue(t1State?.starred ?? false, "t1 must be starred")
        XCTAssertEqual(t1State?.userRating, 4)

        // Track t2: not starred, no rating
        let t2State = result.trackStarStates["t2"]
        XCTAssertNotNil(t2State)
        XCTAssertFalse(t2State?.starred ?? true, "t2 must not be starred")
        XCTAssertNil(t2State?.userRating)
    }

    // MARK: - scrobble.view (65x.1)

    /// Scrobble now-playing (submission=false): verifies URL path, id param,
    /// submission=false param, auth items, and no time param when nil.
    func testScrobbleNowPlayingURLConstruction() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        try await api.scrobble(id: "song-abc", submission: false)

        let captured = MockURLProtocolHandler.capturedRequests.first
        XCTAssertNotNil(captured)
        XCTAssertEqual(captured?.url?.path, "/rest/scrobble.view")

        let items = URLComponents(string: captured?.url?.absoluteString ?? "")?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("id"), "song-abc")
        XCTAssertEqual(q("submission"), "false")
        XCTAssertNil(q("time"), "time param must be absent when nil")
        // Auth params
        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"))
        XCTAssertNotNil(q("s"))
        XCTAssertEqual(q("c"), SubsonicAuth.clientName)
        XCTAssertEqual(q("v"), SubsonicAuth.apiVersion)
        XCTAssertEqual(q("f"), "json")
    }

    /// Scrobble submission (submission=true): verifies submission=true and time param.
    func testScrobbleSubmissionURLConstruction() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        let timestamp: Int64 = 1_700_000_000_000
        try await api.scrobble(id: "song-xyz", submission: true, time: timestamp)

        let captured = MockURLProtocolHandler.capturedRequests.first
        XCTAssertNotNil(captured)
        XCTAssertEqual(captured?.url?.path, "/rest/scrobble.view")

        let items = URLComponents(string: captured?.url?.absoluteString ?? "")?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        XCTAssertEqual(q("id"), "song-xyz")
        XCTAssertEqual(q("submission"), "true")
        XCTAssertEqual(q("time"), "1700000000000")
        // Auth params present
        XCTAssertEqual(q("u"), "alice")
        XCTAssertNotNil(q("t"))
    }

    /// status=ok (empty-body) → success (no throw).
    func testScrobbleStatusOkSucceeds() async throws {
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1"}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        // Must not throw.
        try await api.scrobble(id: "track-1", submission: false)
    }

    /// status=failed → throws mapped APIError.
    func testScrobbleStatusFailedThrows() async {
        let json = """
        {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":70,"message":"Not found"}}}
        """
        MockURLProtocolHandler.responseQueue = [.init(json: json)]

        do {
            try await api.scrobble(id: "track-bad", submission: true)
            XCTFail("Expected throw on status=failed")
        } catch NavidromeAPI.APIError.subsonicError(let code, _) {
            XCTAssertEqual(code, 70)
        } catch {
            XCTFail("Expected .subsonicError but got: \(error)")
        }
    }
}
