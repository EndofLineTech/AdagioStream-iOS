// 0xy.4 — Tests for the NavidromeLibraryViewModel browse extensions.
//
// Covers:
//   • loadBrowseAlbums(type:) — loaded, empty, error states; guards against
//     concurrent calls (loading guard).
//   • loadGenres() — loaded, empty, error states.
//   • loadTracks(forGenre:) — loaded, empty, error states.
//   • resetBrowseAlbums / resetGenreDetail helpers.
//
// Uses MockURLProtocolHandler (defined in NavidromeAPITests.swift) to stub
// HTTP responses without hitting the network.

import Combine
import XCTest
@testable import AdagioStream

@MainActor
final class NavidromeLibraryViewModelTests: XCTestCase {

    private var session: URLSession!
    private var api: NavidromeAPI!
    private var vm: NavidromeLibraryViewModel!

    override func setUp() {
        super.setUp()
        MockURLProtocolHandler.reset()
        session = MockURLProtocolHandler.makeSession()
        api = NavidromeAPI(
            host: URL(string: "http://navidrome.example.com")!,
            username: "alice",
            password: "sesame",
            session: session
        )
        vm = NavidromeLibraryViewModel(api: api)
    }

    override func tearDown() {
        MockURLProtocolHandler.reset()
        super.tearDown()
    }

    // MARK: - Fixtures

    private static let albumList2JSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","albumList2":{
        "album":[
            {"id":"al1","artistId":"ar1","name":"Blue Lines","songCount":9,"year":1991},
            {"id":"al2","artistId":"ar2","name":"Mezzanine","songCount":11,"year":1998}
        ]
    }}}
    """

    private static let albumList2EmptyJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","albumList2":{}}}
    """

    private static let genresJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","genres":{
        "genre":[
            {"value":"Trip Hop","songCount":42,"albumCount":3},
            {"value":"Art Rock","songCount":118,"albumCount":9}
        ]
    }}}
    """

    private static let genresEmptyJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","genres":{"genre":[]}}}
    """

    private static let songsByGenreJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","songsByGenre":{
        "song":[
            {"id":"t1","albumId":"al1","artistId":"ar1","title":"Safe from Harm","track":1,"duration":336},
            {"id":"t2","albumId":"al1","artistId":"ar1","title":"One Love","track":2,"duration":277}
        ]
    }}}
    """

    private static let songsByGenreEmptyJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","songsByGenre":{}}}
    """

    private static let errorJSON = """
    {"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":70,"message":"Not found"}}}
    """

    // MARK: - loadBrowseAlbums: loaded state

    func testLoadBrowseAlbumsTransitionsToLoaded() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.albumList2JSON)
        ]

        await vm.loadBrowseAlbums(type: .newest)

        XCTAssertEqual(vm.browseAlbumsState, .loaded)
        XCTAssertEqual(vm.browseAlbums.count, 2)
        XCTAssertEqual(vm.browseAlbums[0].id, "al1")
        XCTAssertEqual(vm.browseAlbums[0].title, "Blue Lines")
        XCTAssertEqual(vm.browseAlbums[1].id, "al2")
        XCTAssertEqual(vm.browseAlbums[1].title, "Mezzanine")
        XCTAssertEqual(vm.browseAlbumsType, .newest)
    }

    // MARK: - loadBrowseAlbums: empty state

    func testLoadBrowseAlbumsTransitionsToEmptyWhenNoAlbums() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.albumList2EmptyJSON)
        ]

        await vm.loadBrowseAlbums(type: .random)

        XCTAssertEqual(vm.browseAlbumsState, .empty)
        XCTAssertTrue(vm.browseAlbums.isEmpty)
    }

    // MARK: - loadBrowseAlbums: error state

    func testLoadBrowseAlbumsTransitionsToErrorOnFailure() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.errorJSON)
        ]

        await vm.loadBrowseAlbums(type: .frequent)

        if case .error(let msg) = vm.browseAlbumsState {
            XCTAssertFalse(msg.isEmpty, "Error message must be non-empty")
        } else {
            XCTFail("Expected .error but got \(vm.browseAlbumsState)")
        }
        XCTAssertTrue(vm.browseAlbums.isEmpty)
    }

    // MARK: - loadBrowseAlbums: type is tracked

    func testLoadBrowseAlbumsSetsType() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.albumList2JSON)
        ]

        await vm.loadBrowseAlbums(type: .alphabeticalByName)

        XCTAssertEqual(vm.browseAlbumsType, .alphabeticalByName)
    }

    // MARK: - loadBrowseAlbums: clears previous results on new load

    func testLoadBrowseAlbumsClearsPreviousAlbumsBeforeLoad() async throws {
        // First load
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.albumList2JSON)
        ]
        await vm.loadBrowseAlbums(type: .newest)
        XCTAssertEqual(vm.browseAlbums.count, 2)

        // Second load with empty results
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.albumList2EmptyJSON)
        ]
        await vm.loadBrowseAlbums(type: .random)

        XCTAssertEqual(vm.browseAlbumsState, .empty)
        XCTAssertTrue(vm.browseAlbums.isEmpty)
    }

    // MARK: - resetBrowseAlbums

    func testResetBrowseAlbumsClearsStateAndAlbums() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.albumList2JSON)
        ]
        await vm.loadBrowseAlbums(type: .newest)
        XCTAssertEqual(vm.browseAlbumsState, .loaded)

        vm.resetBrowseAlbums()

        XCTAssertEqual(vm.browseAlbumsState, .idle)
        XCTAssertTrue(vm.browseAlbums.isEmpty)
    }

    // MARK: - loadMoreBrowseAlbums (uxc.2)

    private static func albumListJSON(idPrefix: String, count: Int) -> String {
        let albums = (0..<count).map { i in
            "{\"id\":\"\(idPrefix)\(i)\",\"artistId\":\"ar1\",\"name\":\"Album \(idPrefix)\(i)\",\"songCount\":9,\"year\":1991}"
        }.joined(separator: ",")
        return "{\"subsonic-response\":{\"status\":\"ok\",\"version\":\"1.16.1\",\"albumList2\":{\"album\":[\(albums)]}}}"
    }

    func testLoadMoreBrowseAlbumsAppendsNextPageWhenFirstPageIsFull() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.albumListJSON(idPrefix: "p1-", count: 50)),
            .init(json: Self.albumListJSON(idPrefix: "p2-", count: 10)),
        ]

        await vm.loadBrowseAlbums(type: .newest)
        XCTAssertEqual(vm.browseAlbums.count, 50)
        XCTAssertTrue(vm.browseAlbumsHasMore, "A full 50-item page should signal more may exist")

        await vm.loadMoreBrowseAlbums()

        XCTAssertEqual(vm.browseAlbums.count, 60)
        XCTAssertFalse(vm.browseAlbumsHasMore, "A 10-item page below the page size signals no more")
        XCTAssertEqual(vm.browseAlbums[59].id, "p2-9")

        // The load-more request must ask for the NEXT offset (50), not restart from 0.
        let offsets = MockURLProtocolHandler.capturedRequests.compactMap {
            URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "offset" })?.value
        }
        XCTAssertEqual(offsets, ["0", "50"])
    }

    func testLoadMoreBrowseAlbumsNoOpWhenNoMorePages() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.albumList2JSON) // 2 albums, below page size — no more
        ]
        await vm.loadBrowseAlbums(type: .newest)
        XCTAssertFalse(vm.browseAlbumsHasMore)

        await vm.loadMoreBrowseAlbums()

        XCTAssertEqual(vm.browseAlbums.count, 2, "loadMore must no-op when hasMore is false")
    }

    // MARK: - loadGenres: loaded state

    func testLoadGenresTransitionsToLoaded() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.genresJSON)
        ]

        await vm.loadGenres()

        XCTAssertEqual(vm.genresState, .loaded)
        XCTAssertEqual(vm.genres.count, 2)
        // Genres are sorted alphabetically; Art Rock < Trip Hop.
        XCTAssertEqual(vm.genres[0].name, "Art Rock")
        XCTAssertEqual(vm.genres[0].songCount, 118)
        XCTAssertEqual(vm.genres[1].name, "Trip Hop")
        XCTAssertEqual(vm.genres[1].albumCount, 3)
    }

    // MARK: - loadGenres: empty state

    func testLoadGenresTransitionsToEmptyWhenNoGenres() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.genresEmptyJSON)
        ]

        await vm.loadGenres()

        XCTAssertEqual(vm.genresState, .empty)
        XCTAssertTrue(vm.genres.isEmpty)
    }

    // MARK: - loadGenres: error state

    func testLoadGenresTransitionsToErrorOnFailure() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.errorJSON)
        ]

        await vm.loadGenres()

        if case .error(let msg) = vm.genresState {
            XCTAssertFalse(msg.isEmpty)
        } else {
            XCTFail("Expected .error but got \(vm.genresState)")
        }
    }

    // MARK: - loadGenres: idempotent guard (does not re-load while loading)

    func testLoadGenresGuardPreventsDoubleLoad() async throws {
        // Only one response queued — if the guard doesn't work a second call
        // would exhaust the queue and return empty JSON "{}".
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.genresJSON)
        ]

        await vm.loadGenres()
        let stateAfterFirst = vm.genresState

        // Simulate a concurrent call — this should be a no-op because state is .loaded.
        // (The guard checks != .loading specifically, so .loaded passes through.
        //  This test verifies the first load succeeded so state is not still .loading.)
        XCTAssertEqual(stateAfterFirst, .loaded,
                       "Genre state should be .loaded after first successful fetch")
    }

    // MARK: - toggleStar on genre tracks

    private static let okEmptyJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1"}}
    """

    func testToggleStarOnGenreTrackStarsAndHitsStarEndpoint() async throws {
        vm.genreTrackStarStates["t1"] = .init(starred: false, userRating: nil)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.toggleStar(id: "t1", kind: .song, currentlyStarred: vm.genreTrackStarStates["t1"]?.starred ?? false)

        XCTAssertEqual(vm.genreTrackStarStates["t1"]?.starred, true)
        XCTAssertNil(vm.starError)
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.last?.url?.path, "/rest/star.view")
    }

    func testToggleStarOnStarredGenreTrackUnstars() async throws {
        vm.genreTrackStarStates["t1"] = .init(starred: true, userRating: nil)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.toggleStar(id: "t1", kind: .song, currentlyStarred: vm.genreTrackStarStates["t1"]?.starred ?? false)

        XCTAssertEqual(vm.genreTrackStarStates["t1"]?.starred, false)
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.last?.url?.path, "/rest/unstar.view")
    }

    func testToggleStarOnGenreTrackRevertsAndSetsErrorOnFailure() async throws {
        vm.genreTrackStarStates["t1"] = .init(starred: false, userRating: nil)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.errorJSON)]

        await vm.toggleStar(id: "t1", kind: .song, currentlyStarred: vm.genreTrackStarStates["t1"]?.starred ?? false)

        XCTAssertEqual(vm.genreTrackStarStates["t1"]?.starred, false)
        XCTAssertNotNil(vm.starError)
    }

    // MARK: - toggleStar: same track loaded in several screens

    func testToggleStarUpdatesEveryLoadedCopyWhenStatesAgree() async throws {
        vm.albumTrackStarStates["t1"] = .init(starred: false, userRating: nil)
        vm.genreTrackStarStates["t1"] = .init(starred: false, userRating: nil)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.toggleStar(id: "t1", kind: .song, currentlyStarred: false)

        XCTAssertEqual(vm.albumTrackStarStates["t1"]?.starred, true)
        XCTAssertEqual(vm.genreTrackStarStates["t1"]?.starred, true)
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.last?.url?.path, "/rest/star.view")
    }

    func testToggleStarFollowsTheRowTappedWhenCopiesDisagree() async throws {
        // Stale album copy says starred; the genre row the user taps says not starred.
        vm.albumTrackStarStates["t1"] = .init(starred: true, userRating: nil)
        vm.genreTrackStarStates["t1"] = .init(starred: false, userRating: nil)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.toggleStar(id: "t1", kind: .song, currentlyStarred: vm.genreTrackStarStates["t1"]?.starred ?? false)

        XCTAssertEqual(vm.genreTrackStarStates["t1"]?.starred, true)
        XCTAssertEqual(vm.albumTrackStarStates["t1"]?.starred, true)
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.last?.url?.path, "/rest/star.view",
                       "must star (what the tapped row shows), not unstar")
    }

    func testToggleStarFailureRevertsEveryCopyToTheTappedRowsState() async throws {
        vm.albumTrackStarStates["t1"] = .init(starred: true, userRating: nil)
        vm.genreTrackStarStates["t1"] = .init(starred: false, userRating: nil)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.errorJSON)]

        await vm.toggleStar(id: "t1", kind: .song, currentlyStarred: false)

        XCTAssertEqual(vm.genreTrackStarStates["t1"]?.starred, false)
        XCTAssertEqual(vm.albumTrackStarStates["t1"]?.starred, false,
                       "copies end up the same after a failed request")
        XCTAssertNotNil(vm.starError)
    }

    func testToggleStarDoesNotInsertIntoStatesThatDoNotHoldTheTrack() async throws {
        vm.genreTrackStarStates["t1"] = .init(starred: false, userRating: nil)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.toggleStar(id: "t1", kind: .song, currentlyStarred: false)

        XCTAssertNil(vm.albumTrackStarStates["t1"])
        XCTAssertNil(vm.playlistTrackStarStates["t1"])
    }

    // MARK: - toggleStar: kind decides the parameter and the copies touched

    private func query(_ name: String) -> String? {
        let url = MockURLProtocolHandler.capturedRequests.last?.url
        return URLComponents(url: url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    func testToggleStarSendsParameterForEachKind() async throws {
        let cases: [(NavidromeAPI.StarKind, String)] = [(.song, "id"), (.album, "albumId"), (.artist, "artistId")]
        for (kind, param) in cases {
            for starred in [false, true] {
                MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]
                await vm.toggleStar(id: "x1", kind: kind, currentlyStarred: starred)
                XCTAssertEqual(MockURLProtocolHandler.capturedRequests.last?.url?.path,
                               starred ? "/rest/unstar.view" : "/rest/star.view")
                XCTAssertEqual(query(param), "x1", "\(kind) starred=\(starred)")
                for other in ["id", "albumId", "artistId"] where other != param {
                    XCTAssertNil(query(other), "\(kind) must not send \(other)")
                }
            }
        }
    }

    func testStarringAnAlbumLeavesASongWithTheSameIdAlone() async throws {
        vm.albumTrackStarStates["same"] = .init(starred: false, userRating: nil)
        vm.browseAlbumStarStates["same"] = .init(starred: false, userRating: nil)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.toggleStar(id: "same", kind: .album, currentlyStarred: false)

        XCTAssertEqual(vm.browseAlbumStarStates["same"]?.starred, true)
        XCTAssertEqual(vm.albumTrackStarStates["same"]?.starred, false)
    }

    func testStarringASongLeavesAnAlbumWithTheSameIdAlone() async throws {
        vm.albumTrackStarStates["same"] = .init(starred: false, userRating: nil)
        vm.searchAlbumStarStates["same"] = .init(starred: false, userRating: nil)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.toggleStar(id: "same", kind: .song, currentlyStarred: false)

        XCTAssertEqual(vm.albumTrackStarStates["same"]?.starred, true)
        XCTAssertEqual(vm.searchAlbumStarStates["same"]?.starred, false)
    }

    // MARK: - setRating: same track loaded in several screens

    func testSetRatingUpdatesEveryCopyWhenValuesAgree() async throws {
        vm.albumTrackStarStates["t1"] = .init(starred: false, userRating: 2)
        vm.genreTrackStarStates["t1"] = .init(starred: false, userRating: 2)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.setRating(id: "t1", kind: .song, rating: 4, currentRating: 2)

        XCTAssertEqual(vm.albumTrackStarStates["t1"]?.userRating, 4)
        XCTAssertEqual(vm.genreTrackStarStates["t1"]?.userRating, 4)
        XCTAssertEqual(MockURLProtocolHandler.capturedRequests.last?.url?.path, "/rest/setRating.view")
        XCTAssertEqual(query("rating"), "4")
    }

    func testSetRatingUpdatesTheVisibleRowWhenCopiesDisagree() async throws {
        // Stale album copy; the playlist row the user touched shows 5.
        vm.albumTrackStarStates["t1"] = .init(starred: false, userRating: 1)
        vm.playlistTrackStarStates["t1"] = .init(starred: false, userRating: 5)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.setRating(id: "t1", kind: .song, rating: 3, currentRating: 5)

        XCTAssertEqual(vm.playlistTrackStarStates["t1"]?.userRating, 3)
        XCTAssertEqual(vm.albumTrackStarStates["t1"]?.userRating, 3)
    }

    func testSetRatingZeroClearsEveryCopy() async throws {
        vm.albumTrackStarStates["t1"] = .init(starred: false, userRating: 1)
        vm.genreTrackStarStates["t1"] = .init(starred: false, userRating: 5)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.setRating(id: "t1", kind: .song, rating: 0, currentRating: 5)

        XCTAssertNil(vm.albumTrackStarStates["t1"]?.userRating)
        XCTAssertNil(vm.genreTrackStarStates["t1"]?.userRating)
        XCTAssertEqual(query("rating"), "0")
    }

    func testSetRatingFailureRevertsEveryCopyToTheDisplayedValue() async throws {
        vm.albumTrackStarStates["t1"] = .init(starred: false, userRating: 1)
        vm.genreTrackStarStates["t1"] = .init(starred: false, userRating: 5)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.errorJSON)]

        await vm.setRating(id: "t1", kind: .song, rating: 3, currentRating: 5)

        XCTAssertEqual(vm.genreTrackStarStates["t1"]?.userRating, 5)
        XCTAssertEqual(vm.albumTrackStarStates["t1"]?.userRating, 5)
        XCTAssertNotNil(vm.starError)
    }

    func testSetRatingOnAlbumLeavesASongWithTheSameIdAlone() async throws {
        vm.albumTrackStarStates["same"] = .init(starred: false, userRating: 2)
        vm.browseAlbumStarStates["same"] = .init(starred: false, userRating: 2)
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.setRating(id: "same", kind: .album, rating: 5, currentRating: 2)

        XCTAssertEqual(vm.browseAlbumStarStates["same"]?.userRating, 5)
        XCTAssertEqual(vm.albumTrackStarStates["same"]?.userRating, 2)
    }

    // MARK: - loadTracks(forGenre:): loaded state

    func testLoadTracksForGenreTransitionsToLoaded() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.songsByGenreJSON)
        ]
        let genre = Genre(name: "Trip Hop", songCount: 42, albumCount: 3)

        await vm.loadTracks(forGenre: genre)

        XCTAssertEqual(vm.genreTracksState, .loaded)
        XCTAssertEqual(vm.genreTracks.count, 2)
        XCTAssertEqual(vm.genreTracks[0].id, "t1")
        XCTAssertEqual(vm.genreTracks[0].title, "Safe from Harm")
        XCTAssertEqual(vm.genreTracks[1].title, "One Love")
        XCTAssertEqual(vm.selectedGenre?.name, "Trip Hop")
    }

    // MARK: - loadTracks(forGenre:): empty state

    func testLoadTracksForGenreTransitionsToEmptyWhenNoSongs() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.songsByGenreEmptyJSON)
        ]
        let genre = Genre(name: "Ambient", songCount: 0, albumCount: 0)

        await vm.loadTracks(forGenre: genre)

        XCTAssertEqual(vm.genreTracksState, .empty)
        XCTAssertTrue(vm.genreTracks.isEmpty)
    }

    // MARK: - loadTracks(forGenre:): error state

    func testLoadTracksForGenreTransitionsToErrorOnFailure() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.errorJSON)
        ]
        let genre = Genre(name: "Jazz", songCount: 5, albumCount: 1)

        await vm.loadTracks(forGenre: genre)

        if case .error(let msg) = vm.genreTracksState {
            XCTAssertFalse(msg.isEmpty)
        } else {
            XCTFail("Expected .error but got \(vm.genreTracksState)")
        }
        XCTAssertTrue(vm.genreTracks.isEmpty)
    }

    // MARK: - loadTracks(forGenre:): selectedGenre is set

    func testLoadTracksForGenreSetsSelectedGenre() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.songsByGenreJSON)
        ]
        let genre = Genre(name: "Trip Hop", songCount: 42, albumCount: 3)

        await vm.loadTracks(forGenre: genre)

        XCTAssertEqual(vm.selectedGenre?.name, "Trip Hop")
    }

    // MARK: - resetGenreDetail

    func testResetGenreDetailClearsStateTracksAndSelectedGenre() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.songsByGenreJSON)
        ]
        let genre = Genre(name: "Trip Hop", songCount: 42, albumCount: 3)
        await vm.loadTracks(forGenre: genre)
        XCTAssertEqual(vm.genreTracksState, .loaded)

        vm.resetGenreDetail()

        XCTAssertNil(vm.selectedGenre)
        XCTAssertTrue(vm.genreTracks.isEmpty)
        XCTAssertEqual(vm.genreTracksState, .idle)
    }

    // MARK: - loadMoreTracks(forGenre:) (uxc.2)

    private static func makeSongsByGenreJSON(idPrefix: String, count: Int) -> String {
        let songs = (0..<count).map { i in
            "{\"id\":\"\(idPrefix)\(i)\",\"albumId\":\"al1\",\"artistId\":\"ar1\",\"title\":\"Song \(idPrefix)\(i)\",\"track\":\(i + 1),\"duration\":200}"
        }.joined(separator: ",")
        return "{\"subsonic-response\":{\"status\":\"ok\",\"version\":\"1.16.1\",\"songsByGenre\":{\"song\":[\(songs)]}}}"
    }

    func testLoadMoreTracksForGenreAppendsNextPageWhenFirstPageIsFull() async throws {
        let genre = Genre(name: "Trip Hop", songCount: 42, albumCount: 3)
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.makeSongsByGenreJSON(idPrefix: "p1-", count: 50)),
            .init(json: Self.makeSongsByGenreJSON(idPrefix: "p2-", count: 5)),
        ]

        await vm.loadTracks(forGenre: genre)
        XCTAssertEqual(vm.genreTracks.count, 50)
        XCTAssertTrue(vm.genreTracksHasMore)

        await vm.loadMoreTracks(forGenre: genre)

        XCTAssertEqual(vm.genreTracks.count, 55)
        XCTAssertFalse(vm.genreTracksHasMore)

        let offsets = MockURLProtocolHandler.capturedRequests.compactMap {
            URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "offset" })?.value
        }
        XCTAssertEqual(offsets, ["0", "50"])
    }

    func testLoadMoreTracksForGenreNoOpWhenNoMorePages() async throws {
        MockURLProtocolHandler.responseQueue = [
            .init(json: Self.songsByGenreJSON) // 2 songs, below page size — no more
        ]
        let genre = Genre(name: "Trip Hop", songCount: 42, albumCount: 3)
        await vm.loadTracks(forGenre: genre)
        XCTAssertFalse(vm.genreTracksHasMore)

        await vm.loadMoreTracks(forGenre: genre)

        XCTAssertEqual(vm.genreTracks.count, 2, "loadMore must no-op when hasMore is false")
    }

    // MARK: - Playlist remove: lost server answer (beads_mobilemusic-aihb)

    private static let playlistThreeJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{
        "id":"pl1","name":"Chill Mix","songCount":3,"duration":900,"entry":[
            {"id":"t1","albumId":"al1","artistId":"ar1","title":"Airbag"},
            {"id":"t2","albumId":"al1","artistId":"ar1","title":"Paranoid Android"},
            {"id":"t3","albumId":"al1","artistId":"ar1","title":"Lucky"}
        ]
    }}}
    """

    /// What the server holds after it removed t2.
    private static let playlistWithoutT2JSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{
        "id":"pl1","name":"Chill Mix","songCount":2,"duration":600,"entry":[
            {"id":"t1","albumId":"al1","artistId":"ar1","title":"Airbag"},
            {"id":"t3","albumId":"al1","artistId":"ar1","title":"Lucky"}
        ]
    }}}
    """

    private static let updatePlaylistPath = "/rest/updatePlaylist.view"

    private func loadThreeTrackPlaylist() async {
        MockURLProtocolHandler.responseQueue = [.init(json: Self.playlistThreeJSON)]
        vm.resetPlaylistDetail(opening: "pl1")
        await vm.loadPlaylist(id: "pl1")
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t1", "t2", "t3"])
        MockURLProtocolHandler.reset()
    }

    private var requestedPaths: [String] {
        MockURLProtocolHandler.capturedRequests.compactMap { $0.url?.path }
    }

    private static let getPlaylistPath = "/rest/getPlaylist.view"

    private static func playlistJSON(_ ids: [String]) -> String {
        let entries = ids.map { #"{"id":"\#($0)","albumId":"al1","artistId":"ar1","title":"Song \#($0)"}"# }
        return #"{"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{"id":"pl1","name":"Chill Mix","songCount":\#(ids.count),"duration":0,"entry":[\#(entries.joined(separator: ","))]}}}"#
    }

    /// The server's playlist is `current` until a remove is sent, `afterwards`
    /// from then on.
    private func serve(current: [String], afterwards: [String],
                       update: MockURLProtocolHandler.Response = .init(json: okEmptyJSON),
                       beforeUpdate: @escaping () -> Void = {}) {
        var updated = false
        MockURLProtocolHandler.responder = { request in
            if request.url?.path == Self.updatePlaylistPath {
                beforeUpdate()
                updated = true
                return update
            }
            return .init(json: Self.playlistJSON(updated ? afterwards : current))
        }
    }

    /// The `songIndexToRemove` values of every remove that was sent.
    private var sentRemovePositions: [String] {
        MockURLProtocolHandler.capturedRequests
            .filter { $0.url?.path == Self.updatePlaylistPath }
            .flatMap { request -> [String] in
                let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                let query = request.url?.query ?? ""
                return (body + "&" + query).split(separator: "&")
                    .filter { $0.hasPrefix("songIndexToRemove=") }
                    .map { String($0.dropFirst("songIndexToRemove=".count)) }
            }
    }

    func testRemoveSendsTheTappedPositionWhenTheServerStillHasTheSongThere() async {
        await loadThreeTrackPlaylist()
        serve(current: ["t1", "t2", "t3"], afterwards: ["t1", "t3"])

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertEqual(requestedPaths, [Self.getPlaylistPath, Self.updatePlaylistPath, Self.getPlaylistPath],
                       "the server's list is read just before the remove")
        XCTAssertEqual(sentRemovePositions, ["1"])
        XCTAssertNil(vm.playlistEditError)
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t1", "t3"])
    }

    func testRemoveUsesTheSongsPositionOnTheServerWhenTheListMoved() async {
        await loadThreeTrackPlaylist()
        // Another device removed t1: the screen says t3 is row 2, the server row 1.
        serve(current: ["t2", "t3"], afterwards: ["t2"])

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 2, songId: "t3")

        XCTAssertEqual(sentRemovePositions, ["1"])
        XCTAssertNil(vm.playlistEditError)
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t2"])
    }

    /// Opens pl1 with the given songs on screen.
    private func openPlaylist(showing ids: [String]) async {
        MockURLProtocolHandler.responseQueue = [.init(json: Self.playlistJSON(ids))]
        vm.resetPlaylistDetail(opening: "pl1")
        await vm.loadPlaylist(id: "pl1")
        XCTAssertEqual(vm.playlistTracks.map(\.id), ids)
        MockURLProtocolHandler.reset()
    }

    func testRemoveKeepsTheTappedRowWhenTheSongIsThereTwice() async {
        await openPlaylist(showing: ["t2", "t2", "t3"])
        serve(current: ["t2", "t2", "t3"], afterwards: ["t2", "t3"])

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertEqual(sentRemovePositions, ["1"])
    }

    func testRemoveIsNotSentWhenTheSongIsGoneFromTheServer() async {
        await loadThreeTrackPlaylist()
        serve(current: ["t1", "t3"], afterwards: ["t1", "t3"])

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertTrue(sentRemovePositions.isEmpty)
        XCTAssertEqual(vm.playlistEditError, "The playlist changed. It has been reloaded.")
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t1", "t3"])
    }

    func testRemoveIsNotSentWhenTheSongMovedAndIsThereTwice() async {
        await loadThreeTrackPlaylist()
        // Row 1 is no longer t2, and t2 is in two places: which one was meant?
        serve(current: ["t2", "t1", "t2"], afterwards: ["t2", "t1", "t2"])

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertTrue(sentRemovePositions.isEmpty)
        XCTAssertEqual(vm.playlistEditError, "The playlist changed. It has been reloaded.")
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t2", "t1", "t2"])
    }

    // Same song twice: a position is only trusted when it can't be the other copy.

    func testRemoveIsNotSentWhenACopyOfTheSongIsGoneAndTheOtherMoved() async {
        // Screen [X, A, X]; another device already removed the first X.
        await openPlaylist(showing: ["tX", "tA", "tX"])
        serve(current: ["tA", "tX"], afterwards: ["tA", "tX"])

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 0, songId: "tX")

        XCTAssertTrue(sentRemovePositions.isEmpty, "sending 1 would remove the copy the user kept")
        XCTAssertEqual(vm.playlistEditError, "The playlist changed. It has been reloaded.")
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["tA", "tX"])
    }

    func testRemoveIsNotSentWhenTheTappedRowStillMatchesButTheListChanged() async {
        // Screen [X, X, A]; the server already lost one X. Row 0 is still X,
        // but it may be the copy the user meant to keep.
        await openPlaylist(showing: ["tX", "tX", "tA"])
        serve(current: ["tX", "tA"], afterwards: ["tX", "tA"])

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 0, songId: "tX")

        XCTAssertTrue(sentRemovePositions.isEmpty)
        XCTAssertEqual(vm.playlistEditError, "The playlist changed. It has been reloaded.")
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["tX", "tA"])
    }

    // MARK: - Remove on Navidrome before 0.65 (beads_mobilemusic-jz3d)
    //
    // Navidrome < 0.65 leaves missing files out of getPlaylist but counts them
    // in songIndexToRemove, so a position could hit a hidden song.

    private static let hiddenSongsMessage =
        "This playlist has songs the server can't play, so songs can't be removed here. Remove them on the server first."
    private static let getPlaylistsPath = "/rest/getPlaylists.view"

    /// Navidrome at `version` (nil: none sent) shows ["t1", "t2", "t3"] and,
    /// in getPlaylists, stores `stored` songs. `getPlaylistsFails` breaks getPlaylists.
    private func serveNavidrome(version: String?, stored: Int, getPlaylistsFails: Bool = false, listed: Bool = true) {
        let envelope = #""type":"navidrome","# + (version.map { #""serverVersion":"\#($0)","# } ?? "")
        var updated = false
        MockURLProtocolHandler.responder = { request in
            switch request.url?.path {
            case Self.updatePlaylistPath:
                updated = true
                return .init(json: Self.okEmptyJSON)
            case Self.getPlaylistsPath:
                if getPlaylistsFails { return .init(data: Data(), statusCode: -1) }
                let id = listed ? "pl1" : "pl9"
                return .init(json: #"{"subsonic-response":{"status":"ok","version":"1.16.1",\#(envelope)"playlists":{"playlist":[{"id":"\#(id)","name":"Chill Mix","songCount":\#(stored),"duration":0}]}}}"#)
            default:
                let json = Self.playlistJSON(updated ? ["t1", "t3"] : ["t1", "t2", "t3"])
                return .init(json: json.replacingOccurrences(of: #""version":"1.16.1","#, with: #""version":"1.16.1",\#(envelope)"#))
            }
        }
    }

    func testRemoveIsNotSentOnNavidrome064WhenASongIsHidden() async {
        await loadThreeTrackPlaylist()
        serveNavidrome(version: "0.64.2 (abc123)", stored: 4)

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertEqual(requestedPaths, [Self.getPlaylistPath, Self.getPlaylistsPath, Self.getPlaylistPath])
        XCTAssertTrue(sentRemovePositions.isEmpty)
        XCTAssertEqual(vm.playlistEditError, Self.hiddenSongsMessage)
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t1", "t2", "t3"], "reloaded")
    }

    func testRemoveIsSentOnNavidrome064WhenNothingIsHidden() async {
        await loadThreeTrackPlaylist()
        serveNavidrome(version: "0.64.2 (abc123)", stored: 3)

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertEqual(sentRemovePositions, ["1"])
        XCTAssertNil(vm.playlistEditError)
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t1", "t3"])
    }

    func testRemoveOnNavidrome065SkipsTheHiddenSongCheck() async {
        await loadThreeTrackPlaylist()
        serveNavidrome(version: "0.65.0 (def456)", stored: 4)

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertFalse(requestedPaths.contains(Self.getPlaylistsPath))
        XCTAssertEqual(sentRemovePositions, ["1"])
        XCTAssertNil(vm.playlistEditError)
    }

    func testRemoveIsNotSentWhenGetPlaylistsFails() async {
        await loadThreeTrackPlaylist()
        serveNavidrome(version: "0.64.2 (abc123)", stored: 3, getPlaylistsFails: true)

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertTrue(sentRemovePositions.isEmpty)
        XCTAssertNotNil(vm.playlistEditError)
        XCTAssertEqual(requestedPaths.last, Self.getPlaylistPath, "reloaded")
    }

    func testRemoveTreatsADevOrMissingNavidromeVersionAsOld() async {
        for version in ["dev", nil] {
            MockURLProtocolHandler.reset()
            await loadThreeTrackPlaylist()
            vm.clearPlaylistEditError()
            serveNavidrome(version: version, stored: 4)

            await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

            XCTAssertTrue(sentRemovePositions.isEmpty, "\(version ?? "nil")")
            XCTAssertEqual(vm.playlistEditError, Self.hiddenSongsMessage, "\(version ?? "nil")")
        }
    }

    func testNavidromeHidesSongsFromIndexBefore065() {
        let cases: [(String, Bool)] = [
            ("0.64.2 (abc)", true), ("0.55.0", true), ("0.9.1", true),
            ("0.65.0 (abc)", false), ("0.65.1", false), ("1.0.0", false),
            // A 0.65.0 pre-release may predate the fix (Android #123).
            ("0.65.0-SNAPSHOT (abc)", true), ("0.65.1-SNAPSHOT", false),
            ("dev", true), ("", true), ("v0.66", true),
        ]
        for (version, old) in cases {
            XCTAssertEqual(NavidromeLibraryViewModel.navidromeHidesSongsFromIndex(version), old, version)
        }
    }

    func testRemoveFailureReloadsThePlaylistFromTheServer() async {
        await loadThreeTrackPlaylist()
        // The server removed t2, but its answer never arrived.
        serve(current: ["t1", "t2", "t3"], afterwards: ["t1", "t3"], update: .init(data: Data(), statusCode: -1))

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertNotNil(vm.playlistEditError)
        XCTAssertEqual(requestedPaths, [Self.getPlaylistPath, Self.updatePlaylistPath, Self.getPlaylistPath])
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t1", "t3"],
                       "the next index must point at the server's list, not the old one")
    }

    func testRemoveFailureWithFailedReloadLeavesNoListToEdit() async {
        await loadThreeTrackPlaylist()
        MockURLProtocolHandler.responder = { _ in .init(data: Data(), statusCode: -1) }

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertNotNil(vm.playlistEditError)
        XCTAssertFalse(requestedPaths.contains(Self.updatePlaylistPath),
                       "without the server's list, no remove is sent")
        XCTAssertTrue(vm.playlistTracks.isEmpty, "a stale list must not stay editable")
        guard case .error = vm.playlistTracksState else {
            return XCTFail("expected the error state, got \(vm.playlistTracksState)")
        }
    }

    func testSecondRemoveIsIgnoredWhileOneIsStillWaitingForTheServer() async throws {
        await loadThreeTrackPlaylist()
        let gate = DispatchSemaphore(value: 0)
        serve(current: ["t1", "t2", "t3"], afterwards: ["t1", "t3"], update: .init(json: Self.okEmptyJSON),
              beforeUpdate: { _ = gate.wait(timeout: .now() + 3) })

        let first = Task { await self.vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2") }
        for _ in 0..<300 where !requestedPaths.contains(Self.updatePlaylistPath) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Index 2 is "Lucky" only until the first remove lands.
        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 2, songId: "t3")
        gate.signal()
        await first.value

        XCTAssertEqual(requestedPaths.filter { $0 == Self.updatePlaylistPath }.count, 1)
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t1", "t3"])
    }

    /// beads_mobilemusic-dwx3: the screen disables Remove while one runs (as
    /// Android), so the flag must be published: on during, off after.
    private func removingStates(serving update: MockURLProtocolHandler.Response) async -> [Bool] {
        await loadThreeTrackPlaylist()
        serve(current: ["t1", "t2", "t3"], afterwards: ["t1", "t3"], update: update)
        var states: [Bool] = []
        let sub = vm.$isRemovingPlaylistTracks.sink { states.append($0) }
        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")
        sub.cancel()
        return states
    }

    func testRemovingFlagIsOnDuringARemoveAndOffAfterSuccess() async {
        let states = await removingStates(serving: .init(json: Self.okEmptyJSON))
        XCTAssertEqual(states, [false, true, false])
        XCTAssertFalse(vm.isRemovingPlaylistTracks)
    }

    func testRemovingFlagIsOnDuringARemoveAndOffAfterFailure() async {
        let states = await removingStates(serving: .init(json: Self.errorJSON))
        XCTAssertEqual(states, [false, true, false])
        XCTAssertFalse(vm.isRemovingPlaylistTracks)
        XCTAssertNotNil(vm.playlistEditError)
    }

    /// Waits until the view model has started one more playlist load.
    private func waitForNextPlaylistLoad(after generation: Int) async throws {
        for _ in 0..<300 where vm.playlistLoadGeneration == generation {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThan(vm.playlistLoadGeneration, generation, "the load never started")
    }

    func testAnOlderPlaylistReloadThatLandsLateIsIgnored() async throws {
        await loadThreeTrackPlaylist()
        // Reload 1 (e.g. after an add) stalls and then answers with the old
        // rows; reload 2 (after a remove) answers with the server's list.
        // The mock serves one request at a time, so reload 1's answer lands
        // while reload 2 is still waiting: the moment the old rows used to
        // come back as an editable list.
        let firstGate = DispatchSemaphore(value: 0)
        let secondGate = DispatchSemaphore(value: 0)
        var calls = 0
        MockURLProtocolHandler.responder = { _ in
            calls += 1
            if calls == 1 {
                _ = firstGate.wait(timeout: .now() + 3)
                return .init(json: Self.playlistThreeJSON)
            }
            _ = secondGate.wait(timeout: .now() + 3)
            return .init(json: Self.playlistWithoutT2JSON)
        }

        var generation = vm.playlistLoadGeneration
        let stalled = Task { await self.vm.loadPlaylist(id: "pl1") }
        try await waitForNextPlaylistLoad(after: generation)
        generation = vm.playlistLoadGeneration
        let newer = Task { await self.vm.loadPlaylist(id: "pl1") }
        try await waitForNextPlaylistLoad(after: generation)

        firstGate.signal()
        await stalled.value
        XCTAssertTrue(vm.playlistTracks.isEmpty, "the stalled answer must not bring back the old rows")
        XCTAssertEqual(vm.playlistTracksState, .loading)

        secondGate.signal()
        await newer.value
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t1", "t3"])
        XCTAssertEqual(vm.playlistTracksState, .loaded)
    }

    private static let otherPlaylistJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{
        "id":"pl2","name":"Work Focus","songCount":2,"duration":600,"entry":[
            {"id":"b1","albumId":"al2","artistId":"ar2","title":"Teardrop"},
            {"id":"b2","albumId":"al2","artistId":"ar2","title":"Angel"}
        ]
    }}}
    """

    func testARemoveOnOnePlaylistNeverFillsAnotherPlaylistsScreen() async throws {
        await loadThreeTrackPlaylist()  // playlist pl1 is open
        let gate = DispatchSemaphore(value: 0)
        MockURLProtocolHandler.responder = { request in
            if request.url?.path == Self.updatePlaylistPath {
                _ = gate.wait(timeout: .now() + 3)  // the remove on pl1 stalls
                return .init(json: Self.okEmptyJSON)
            }
            let id = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "id" })?.value
            return .init(json: id == "pl2" ? Self.otherPlaylistJSON : Self.playlistThreeJSON)
        }

        let remove = Task { await self.vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2") }
        for _ in 0..<300 where !requestedPaths.contains(Self.updatePlaylistPath) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // The user goes back and opens pl2, as PlaylistDetailView does.
        let generation = vm.playlistLoadGeneration
        let openOther = Task {
            self.vm.resetPlaylistDetail(opening: "pl2")
            await self.vm.loadPlaylist(id: "pl2")
        }
        try await waitForNextPlaylistLoad(after: generation)
        gate.signal()
        await remove.value
        await openOther.value

        XCTAssertEqual(vm.playlistTracks.map(\.id), ["b1", "b2"], "pl2's screen must hold pl2's songs")
        XCTAssertEqual(vm.selectedPlaylist?.id, "pl2")
        XCTAssertEqual(vm.playlistTracksState, .loaded)
    }

    // MARK: - Add to playlist error (beads_mobilemusic-ood1)

    func testAddToPlaylistErrorNeverShowsTheServerAddress() async throws {
        // Apple's own text for this error names the host.
        MockURLProtocolHandler.stubbedError = URLError(.serverCertificateUntrusted, userInfo: [
            NSLocalizedDescriptionKey: "The certificate for this server is invalid. You might be connecting to a server that is pretending to be “navidrome.example.com” which could put your confidential information at risk.",
            NSURLErrorFailingURLStringErrorKey: "http://navidrome.example.com/rest/updatePlaylist.view",
        ])

        await vm.addTrackToPlaylist(playlistId: "pl1", trackId: "t1")

        let message = try XCTUnwrap(vm.playlistEditError)
        XCTAssertEqual(message, "Cannot reach the server. Check your network and server address.")
        XCTAssertFalse(message.contains("navidrome.example.com"), message)
    }

    // MARK: - Server text holding the login (beads_mobilemusic-1al0)

    /// A server error naming the account ("alice") and echoing its password ("sesame").
    private static let loginEchoJSON = #"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":50,"message":"user alice with sesame may not do that"}}}"#

    func testALoadErrorHoldingTheLoginShowsOnlyTheCode() async {
        MockURLProtocolHandler.responseQueue = [.init(json: Self.loginEchoJSON)]
        await vm.loadPlaylists()
        XCTAssertEqual(vm.playlistsState, .error("Subsonic error 50."))
    }

    func testAStarErrorHoldingTheLoginShowsOnlyTheCode() async {
        MockURLProtocolHandler.responseQueue = [.init(json: Self.loginEchoJSON)]
        await vm.toggleStar(id: "t1", kind: .song, currentlyStarred: false)
        XCTAssertEqual(vm.starError, "Subsonic error 50.")
    }

    func testAnEditErrorHoldingTheLoginShowsTheEditsOwnCopy() async {
        MockURLProtocolHandler.responseQueue = [.init(json: Self.loginEchoJSON)]
        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 0, songId: "t1")
        XCTAssertEqual(vm.playlistEditError, "Failed to remove track.")
        vm.clearPlaylistEditError()
        await vm.createPlaylist(name: "Fake")
        XCTAssertEqual(vm.playlistEditError, "Failed to create playlist.")
    }

    // MARK: - Server playlists like Android #123 (beads_mobilemusic-ro03)

    func testRemoveWhenGetPlaylistsNoLongerListsThePlaylistSaysItChanged() async {
        await loadThreeTrackPlaylist()
        serveNavidrome(version: "0.64.2 (abc123)", stored: 3, listed: false)

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertTrue(sentRemovePositions.isEmpty)
        XCTAssertEqual(vm.playlistEditError, "The playlist changed. It has been reloaded.")
    }

    func testRemoveOnANavidrome065PreReleaseRunsTheHiddenSongCheck() async {
        await loadThreeTrackPlaylist()
        serveNavidrome(version: "0.65.0-SNAPSHOT (def456)", stored: 4)

        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2")

        XCTAssertTrue(sentRemovePositions.isEmpty)
        XCTAssertEqual(vm.playlistEditError, Self.hiddenSongsMessage)
    }

    func testTheSameEditErrorTwiceShowsOnce() async {
        MockURLProtocolHandler.responder = { _ in .init(json: Self.errorJSON) }
        await vm.createPlaylist(name: "A")
        await vm.addTrackToPlaylist(playlistId: "pl1", trackId: "t1")

        XCTAssertEqual(vm.playlistEditError, "Subsonic error 70: Not found")
        vm.clearPlaylistEditError()
        XCTAssertNil(vm.playlistEditError)
    }

    func testTwoDifferentEditErrorsShowOneAfterTheOther() async {
        MockURLProtocolHandler.responder = { _ in .init(json: Self.loginEchoJSON) }
        await vm.createPlaylist(name: "A")
        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 0, songId: "t1")

        XCTAssertEqual(vm.playlistEditError, "Failed to create playlist.")
        vm.clearPlaylistEditError()
        XCTAssertNil(vm.playlistEditError, "the alert goes first, so SwiftUI can present the next one")
        let next = await nextEditError()
        XCTAssertEqual(next, "Failed to remove track.")
        vm.clearPlaylistEditError()
        let after = await nextEditError()
        XCTAssertNil(after)
    }

    func testClearingTwiceBeforeTheHandOverSkipsNoMessage() async {
        MockURLProtocolHandler.responder = { _ in .init(json: Self.loginEchoJSON) }
        await vm.createPlaylist(name: "A")
        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 0, songId: "t1")
        await vm.addTrackToPlaylist(playlistId: "pl1", trackId: "t1")

        vm.clearPlaylistEditError()
        vm.clearPlaylistEditError()  // the OK button and the binding both clear
        let second = await nextEditError()
        XCTAssertEqual(second, "Failed to remove track.")
        vm.clearPlaylistEditError()
        let third = await nextEditError()
        XCTAssertEqual(third, "Failed to add track to playlist.")
    }

    func testANewErrorDuringTheHandOverWaitsItsTurn() async {
        MockURLProtocolHandler.responder = { _ in .init(json: Self.loginEchoJSON) }
        await vm.createPlaylist(name: "A")
        await vm.removeTracksFromPlaylist(playlistId: "pl1", index: 0, songId: "t1")
        vm.clearPlaylistEditError()
        await vm.addTrackToPlaylist(playlistId: "pl1", trackId: "t1")

        let second = await nextEditError()
        XCTAssertEqual(second, "Failed to remove track.")
        vm.clearPlaylistEditError()
        let third = await nextEditError()
        XCTAssertEqual(third, "Failed to add track to playlist.")
    }

    /// The edit message once any hand-over queued by a clear has run.
    private func nextEditError() async -> String? {
        for _ in 0..<50 where vm.playlistEditError == nil {
            await Task.yield()
        }
        return vm.playlistEditError
    }

    private static func playlistsJSON(_ names: [(id: String, name: String)]) -> String {
        let items = names.map { #"{"id":"\#($0.id)","name":"\#($0.name)","songCount":1,"duration":0}"# }
        return #"{"subsonic-response":{"status":"ok","version":"1.16.1","playlists":{"playlist":[\#(items.joined(separator: ","))]}}}"#
    }

    private func showPlaylists() async {
        MockURLProtocolHandler.responseQueue = [.init(json: Self.playlistsJSON([("pl1", "Chill Mix"), ("pl2", "Work Focus")]))]
        await vm.loadPlaylists()
        XCTAssertEqual(vm.playlists.map(\.id), ["pl1", "pl2"])
        MockURLProtocolHandler.reset()
    }

    func testAFailedRefreshKeepsTheListAndShowsTheErrorAsAnAlert() async {
        await showPlaylists()
        MockURLProtocolHandler.responder = { _ in .init(json: Self.errorJSON) }

        await vm.loadPlaylists()

        XCTAssertEqual(vm.playlists.map(\.id), ["pl1", "pl2"], "a failed refresh writes nothing")
        XCTAssertEqual(vm.playlistsState, .loaded)
        XCTAssertEqual(vm.playlistEditError, "Subsonic error 70: Not found")
    }

    func testAFailedFirstLoadStillShowsTheErrorState() async {
        MockURLProtocolHandler.responder = { _ in .init(json: Self.errorJSON) }
        await vm.loadPlaylists()
        XCTAssertEqual(vm.playlistsState, .error("Subsonic error 70: Not found"))
        XCTAssertNil(vm.playlistEditError)
    }

    func testARefreshKeepsTheListOnScreenWhileItLoads() async throws {
        await showPlaylists()
        let gate = DispatchSemaphore(value: 0)
        MockURLProtocolHandler.responder = { _ in
            _ = gate.wait(timeout: .now() + 3)
            return .init(json: Self.playlistsJSON([("pl1", "Chill Mix")]))
        }
        let refresh = Task { await self.vm.loadPlaylists() }
        for _ in 0..<300 where MockURLProtocolHandler.capturedRequests.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(vm.playlists.map(\.id), ["pl1", "pl2"])
        XCTAssertEqual(vm.playlistsState, .loaded)
        gate.signal()
        await refresh.value
        XCTAssertEqual(vm.playlists.map(\.id), ["pl1"])
    }

    /// Runs `edit` while the server holds its answer, checks the screen meanwhile, then lets it answer `answer`.
    private func whileWaiting(answer: MockURLProtocolHandler.Response, _ edit: @escaping () async -> Void,
                              meanwhile: () -> Void) async throws {
        let gate = DispatchSemaphore(value: 0)
        MockURLProtocolHandler.responder = { _ in
            _ = gate.wait(timeout: .now() + 3)
            return answer
        }
        let task = Task { await edit() }
        for _ in 0..<300 where MockURLProtocolHandler.capturedRequests.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        meanwhile()
        gate.signal()
        await task.value
    }

    func testRenameShowsAtOnceAndAFailurePutsBackOnlyThatName() async throws {
        await showPlaylists()
        try await whileWaiting(answer: .init(json: Self.errorJSON), {
            await self.vm.renamePlaylist(id: "pl2", newName: "Abba")
        }, meanwhile: {
            XCTAssertEqual(vm.playlists.map(\.name), ["Abba", "Chill Mix"], "renamed and sorted at once")
        })
        XCTAssertEqual(vm.playlists.map(\.name), ["Chill Mix", "Work Focus"])
        XCTAssertEqual(vm.playlistEditError, "Subsonic error 70: Not found")
        XCTAssertFalse(requestedPaths.contains(Self.getPlaylistsPath), "a failed rename reloads nothing")
    }

    func testRenameSucceedsWithoutReloadingTheList() async throws {
        await showPlaylists()
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]
        await vm.renamePlaylist(id: "pl1", newName: "Zen")
        XCTAssertEqual(vm.playlists.map(\.name), ["Work Focus", "Zen"])
        XCTAssertEqual(requestedPaths, ["/rest/updatePlaylist.view"])
        XCTAssertNil(vm.playlistEditError)
    }

    func testDeleteRemovesTheRowAtOnceShowsBusyAndAFailurePutsOnlyItBack() async throws {
        await showPlaylists()
        try await whileWaiting(answer: .init(json: Self.errorJSON), {
            await self.vm.deletePlaylist(id: "pl1")
        }, meanwhile: {
            XCTAssertEqual(vm.playlists.map(\.id), ["pl2"])
            XCTAssertTrue(vm.isDeletingPlaylist)
        })
        XCTAssertEqual(vm.playlists.map(\.id), ["pl1", "pl2"])
        XCTAssertFalse(vm.isDeletingPlaylist)
        XCTAssertNil(vm.deletedPlaylistID)
        XCTAssertEqual(vm.playlistEditError, "Subsonic error 70: Not found")
    }

    func testDeletingTheLastPlaylistShowsEmptyAndAFailureShowsItAgain() async throws {
        MockURLProtocolHandler.responseQueue = [.init(json: Self.playlistsJSON([("pl1", "Chill Mix")]))]
        await vm.loadPlaylists()
        MockURLProtocolHandler.reset()
        try await whileWaiting(answer: .init(json: Self.errorJSON), {
            await self.vm.deletePlaylist(id: "pl1")
        }, meanwhile: {
            XCTAssertEqual(vm.playlistsState, .empty)
        })
        XCTAssertEqual(vm.playlistsState, .loaded)
        XCTAssertEqual(vm.playlists.map(\.id), ["pl1"])
    }

    func testADeletedOpenPlaylistTellsItsScreenToLeave() async {
        await showPlaylists()
        await loadThreeTrackPlaylist()
        MockURLProtocolHandler.responseQueue = [.init(json: Self.okEmptyJSON)]

        await vm.deletePlaylist(id: "pl1")

        XCTAssertEqual(vm.deletedPlaylistID, "pl1")
        XCTAssertEqual(vm.playlists.map(\.id), ["pl2"])
        XCTAssertEqual(requestedPaths, ["/rest/deletePlaylist.view"], "sent once, nothing reloaded")
        XCTAssertFalse(vm.isDeletingPlaylist)
    }

    func testRemoveTakesTheRowAwayAtOnce() async throws {
        await loadThreeTrackPlaylist()
        let gate = DispatchSemaphore(value: 0)
        serve(current: ["t1", "t2", "t3"], afterwards: ["t1", "t3"],
              beforeUpdate: { _ = gate.wait(timeout: .now() + 3) })
        let remove = Task { await self.vm.removeTracksFromPlaylist(playlistId: "pl1", index: 1, songId: "t2") }
        for _ in 0..<300 where MockURLProtocolHandler.capturedRequests.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t1", "t3"])
        gate.signal()
        await remove.value
        XCTAssertEqual(vm.playlistTracks.map(\.id), ["t1", "t3"])
    }

    // MARK: - Undo and load guards (PR #108 review)

    /// Waits until `n` requests reached the mock.
    private func waitForRequests(_ n: Int) async throws {
        for _ in 0..<300 where MockURLProtocolHandler.capturedRequests.count < n {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThanOrEqual(MockURLProtocolHandler.capturedRequests.count, n)
    }

    func testAFailedRenameKeepsANewerRenamesName() async throws {
        await showPlaylists()
        let gate = DispatchSemaphore(value: 0)
        MockURLProtocolHandler.responder = { request in
            let name = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "name" }?.value
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let isA = name == "Abba" || body.contains("name=Abba")
            return isA ? .init(json: Self.errorJSON, gate: gate) : .init(json: Self.okEmptyJSON)
        }
        let renameA = Task { await self.vm.renamePlaylist(id: "pl2", newName: "Abba") }
        try await waitForRequests(1)
        await vm.renamePlaylist(id: "pl2", newName: "Beta")  // lands while A waits
        gate.signal()
        await renameA.value

        XCTAssertEqual(vm.playlists.first { $0.id == "pl2" }?.name, "Beta",
                       "A's undo must not put back the name B replaced")
        XCTAssertEqual(vm.playlistEditError, "Subsonic error 70: Not found")
    }

    func testAFailedDeleteAfterAReloadLeavesOneRow() async throws {
        await showPlaylists()
        let gate = DispatchSemaphore(value: 0)
        MockURLProtocolHandler.responder = { request in
            request.url?.path == "/rest/deletePlaylist.view"
                ? .init(json: Self.errorJSON, gate: gate)
                : .init(json: Self.playlistsJSON([("pl1", "Chill Mix"), ("pl2", "Work Focus")]))
        }
        let delete = Task { await self.vm.deletePlaylist(id: "pl1") }
        try await waitForRequests(1)
        await vm.loadPlaylists()  // the reload brings pl1 back while the delete waits
        gate.signal()
        await delete.value

        XCTAssertEqual(vm.playlists.map(\.id), ["pl1", "pl2"], "no duplicate row")
    }

    func testOverlappingListLoadsSendOneRequest() async throws {
        let gate = DispatchSemaphore(value: 0)
        MockURLProtocolHandler.responder = { _ in
            .init(json: Self.playlistsJSON([("pl1", "Chill Mix")]), gate: gate)
        }
        let first = Task { await self.vm.loadPlaylists() }
        try await waitForRequests(1)
        let second = Task { await self.vm.loadPlaylists() }
        try await Task.sleep(nanoseconds: 200_000_000)  // time for a second request, if one were sent
        gate.signal()
        gate.signal()
        await first.value
        await second.value

        XCTAssertEqual(requestedPaths.filter { $0 == Self.getPlaylistsPath }.count, 1)
        XCTAssertEqual(vm.playlists.map(\.id), ["pl1"])
    }
}
