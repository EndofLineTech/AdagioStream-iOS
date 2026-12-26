import SwiftUI

struct SavedSongRowView: View {
    let song: SavedSong
    @Environment(\.openURL) private var openURL

    private var searchQuery: String { Self.searchQuery(for: song) }

    /// "artist title", as Android (parity-t68.20).
    static func searchQuery(for song: SavedSong) -> String {
        "\(song.artistDisplay) \(song.title)"
    }

    var body: some View {
        HStack(spacing: 12) {
            if let artworkURL = song.artworkURL {
                RetryableAsyncImage(url: artworkURL, width: 40, height: 40, cornerRadius: 8, persistent: false)
            } else if let logoURL = song.channelLogoURL {
                RetryableAsyncImage(url: logoURL, width: 40, height: 40, cornerRadius: 8)
            } else {
                Image(systemName: "music.note")
                    .frame(width: 40, height: 40)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Text(song.artistDisplay)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(song.channelName)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .accessibilityElement(children: .combine)

            Spacer()

            // uxd.4: the row previously had zero tap target — the Spotify/
            // Apple Music actions were long-press-menu only. This trailing
            // Menu gives the same actions a visible, discoverable affordance
            // (the long-press context menu below still works too).
            Menu {
                Button {
                    searchSpotify()
                } label: {
                    Label("Search on Spotify", systemImage: "magnifyingglass")
                }
                Button {
                    if let url = Self.youTubeMusicSearchURL(for: searchQuery) { openURL(url) }
                } label: {
                    Label("Search on YouTube Music", systemImage: "magnifyingglass")
                }
                Button {
                    Task { await searchAppleMusic() }
                } label: {
                    Label("Search on Apple Music", systemImage: "magnifyingglass")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("More options for \(song.title)")
        }
        .contextMenu {
            Button {
                searchSpotify()
            } label: {
                Label("Search on Spotify", systemImage: "magnifyingglass")
            }
            Button {
                if let url = Self.youTubeMusicSearchURL(for: searchQuery) { openURL(url) }
            } label: {
                Label("Search on YouTube Music", systemImage: "magnifyingglass")
            }
            Button {
                Task { await searchAppleMusic() }
            } label: {
                Label("Search on Apple Music", systemImage: "magnifyingglass")
            }
        }
    }

    private func searchSpotify() {
        guard let appURL = Self.spotifyAppURL(for: searchQuery),
              let webURL = Self.spotifyWebURL(for: searchQuery) else { return }
        if UIApplication.shared.canOpenURL(appURL) {
            openURL(appURL)
        } else {
            openURL(webURL)
        }
    }

    /// Percent-encodes everything outside RFC 3986 unreserved, like Android's
    /// `Uri.encode`. Safe for both a path segment (Spotify) and a query value
    /// (Apple Music, iTunes, YouTube Music): `&` `+` `=` `#` `?` `/` `%` all encode.
    nonisolated static func encodeSearchTerm(_ query: String) -> String? {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return query.addingPercentEncoding(withAllowedCharacters: unreserved)
    }

    nonisolated static func spotifyAppURL(for query: String) -> URL? {
        encodeSearchTerm(query).flatMap { URL(string: "spotify:search:\($0)") }
    }

    nonisolated static func spotifyWebURL(for query: String) -> URL? {
        encodeSearchTerm(query).flatMap { URL(string: "https://open.spotify.com/search/\($0)") }
    }

    nonisolated static func appleMusicSearchURL(for query: String) -> URL? {
        encodeSearchTerm(query).flatMap { URL(string: "https://music.apple.com/us/search?term=\($0)") }
    }

    nonisolated static func iTunesLookupURL(for query: String) -> URL? {
        encodeSearchTerm(query).flatMap { URL(string: "https://itunes.apple.com/search?term=\($0)&media=music&limit=1") }
    }

    /// Matches Android's `https://music.youtube.com/search?q=${Uri.encode(query)}`:
    /// everything outside RFC 3986 unreserved is percent-encoded, so `&`/`+`/`=`
    /// in a title can't split the query.
    nonisolated static func youTubeMusicSearchURL(for query: String) -> URL? {
        encodeSearchTerm(query).flatMap { URL(string: "https://music.youtube.com/search?q=\($0)") }
    }

    private func searchAppleMusic() async {
        // Use iTunes Search API to get a direct link to the song in Apple Music
        if let url = Self.iTunesLookupURL(for: searchQuery),
           let (data, _) = try? await APISession.itunes.data(from: url),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let results = json["results"] as? [[String: Any]],
           let first = results.first,
           let trackURL = first["trackViewUrl"] as? String,
           let directURL = URL(string: trackURL) {
            openURL(directURL)
        } else {
            // Fallback to search page
            if let url = Self.appleMusicSearchURL(for: searchQuery) { openURL(url) }
        }
    }
}
