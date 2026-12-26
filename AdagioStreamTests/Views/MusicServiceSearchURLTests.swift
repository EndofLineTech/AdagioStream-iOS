import XCTest
@testable import AdagioStream

/// beads_mobilemusic-1tw: Spotify / Apple Music / iTunes lookup links must
/// percent-encode everything outside RFC 3986 unreserved (like Android's Uri.encode).
final class MusicServiceSearchURLTests: XCTestCase {

    private let cases: [(input: String, encoded: String)] = [
        ("Hey Jude The Beatles", "Hey%20Jude%20The%20Beatles"),
        ("Simon & Garfunkel", "Simon%20%26%20Garfunkel"),
        ("C+C Music Factory", "C%2BC%20Music%20Factory"),
        ("Song #1", "Song%20%231"),
        ("Why? a=b", "Why%3F%20a%3Db"),
        ("AC/DC", "AC%2FDC"),
        ("100% Pure", "100%25%20Pure"),
        ("Don't Stop", "Don%27t%20Stop"),
        ("Beyoncé", "Beyonc%C3%A9"),
        ("Party 🎉", "Party%20%F0%9F%8E%89"),
    ]

    func testSpotifyURLs() {
        for c in cases {
            XCTAssertEqual(SavedSongRowView.spotifyAppURL(for: c.input)?.absoluteString, "spotify:search:\(c.encoded)", c.input)
            XCTAssertEqual(SavedSongRowView.spotifyWebURL(for: c.input)?.absoluteString, "https://open.spotify.com/search/\(c.encoded)", c.input)
        }
    }

    func testAppleMusicURLs() {
        for c in cases {
            XCTAssertEqual(SavedSongRowView.appleMusicSearchURL(for: c.input)?.absoluteString, "https://music.apple.com/us/search?term=\(c.encoded)", c.input)
            XCTAssertEqual(SavedSongRowView.iTunesLookupURL(for: c.input)?.absoluteString, "https://itunes.apple.com/search?term=\(c.encoded)&media=music&limit=1", c.input)
        }
    }

    func testQueryValueRoundTripsThroughURLComponents() throws {
        let q = "Simon & Garfunkel +=#?/%"
        let url = try XCTUnwrap(SavedSongRowView.appleMusicSearchURL(for: q))
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.value, q)
    }

    /// parity-t68.20: "artist title", as Android's LovedTracksScreen.
    func testASavedSongIsSearchedAsArtistThenTitle() {
        let song = SavedSong(trackID: "t", title: "Hey Jude", artists: ["The Beatles", "Billy Preston"], artworkURLString: nil,
                             channelName: "C", channelLogoURLString: nil)
        XCTAssertEqual(SavedSongRowView.searchQuery(for: song), "The Beatles, Billy Preston Hey Jude")
    }
}
