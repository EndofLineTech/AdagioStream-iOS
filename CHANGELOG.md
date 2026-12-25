# Changelog

All notable changes to Adagio Stream are documented in this file.

Format follows [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

## Releases

App Store builds are tagged `v<MARKETING_VERSION>-b<CURRENT_PROJECT_VERSION>` on the
commit that bumps `CURRENT_PROJECT_VERSION` in `project.yml`.
Example: the v1.2 series that ships the Navidrome feature set would be
tagged `v1.2-b168` on the build-168 bump commit.  Do not create tags
for internal or TestFlight-only builds; tag only the commit that
corresponds to an actual App Store submission (or a TestFlight build
submitted to external testers).  Xcode Cloud auto-increments the real
TestFlight build number — `CURRENT_PROJECT_VERSION` in `project.yml`
is the baseline; keep it in step (+1 per significant change) to avoid
large jumps that delay ASC processing.

---

## [Unreleased] — v1.2 series

### Added

- **Pause live radio** — Pausing a station, or a call or Siri interrupting it, now
  saves up to 2 minutes, and playback picks up at the exact spot where it stopped.
  LIVE jumps back to the broadcast. Turn it off with "Save audio when paused" in
  Advanced settings. Stations with several quality levels play as before.
- **Channel search in CarPlay** — On iOS 27 or later, the magnifying glass in CarPlay
  finds channels and custom playlist entries by name.
- **Sleep timer** — Pause radio, music, audiobooks or podcasts after 5 to 60 minutes
  of listening, with the last 10 seconds fading out, or at the end of the chapter,
  episode or track. It's the moon button on Now Playing, and the time runs only while
  something is playing.
- **SiriusXM group selection** — Choose exact channel groups for now-playing
  matching independently on iPhone, iPad, and Apple TV.
- **Navidrome music library** — Connect a Navidrome (or any Subsonic-compatible)
  server as a music provider alongside existing M3U and Xtream Codes providers.
  - Browse artists, albums, and genres with cover art.
  - Library tab added to the main interface (Live / Library / Loved / Custom M3Us / Settings).
  - Full-text search across artists, albums, and songs.
  - Playlist browsing, playback as a queue, and full playlist editing
    (create, rename, delete, add/remove tracks).
  - Queue playback with next/previous navigation, auto-advance, shuffle, and
    repeat; lock-screen scrubber and progress display.
  - Scrobble track plays to the Navidrome server (now-playing notification +
    submission after the play threshold).
  - Star/unstar tracks and set ratings (server-side favorites and ratings,
    kept separate from the IPTV channel-favorites list).
  - Starred indicator and play counts surfaced in browse rows.
  - Offline downloads with background URLSession, byte-range resume, and a
    per-track / bulk download UI with storage management.
  - Local-first playback — downloaded tracks play from disk; offline mode
    falls back to local library when the server is unreachable.
  - CarPlay music library browse (artists / albums / playlists → play) and
    now-playing shuffle/repeat controls; Up Next queue list for jumping
    within a music queue.
  - Token + salt MD5 authentication (Subsonic API standard).

### Changed

- While a station is connecting, the play/pause button shows and says Pause, as a tap
  cancels the start (player, mini player, Apple TV, VoiceOver).
- CarPlay now-playing controls extended with shuffle/repeat buttons for
  music playback (IPTV radio controls unchanged).
- `PinnedURLSession` renamed to `APISession` — the class does not pin
  certificates; the old name was misleading (ATS hygiene).
- Internal redundancy cleanup across views and services (no user-visible
  change).

### Fixed

- With two Audiobookshelf accounts, a place saved offline now goes only to the account
  and server it was played with, also for a single sign-on account with no user name,
  and for two servers on one machine (another port or path). The same user's account
  added again takes it only once the old account is gone.
- A place saved by an older version goes only to a server that has the book, and waits
  while two accounts are on the same server.
- A place that couldn't be sent is never sent after a newer one the server already has,
  also after a restart, and a place from before Delete All My Data no longer comes back.
- Playing another audiobook or episode first saves where the last one stopped, or keeps
  it to send later (also when the server has an error, or no longer knows the session),
  before its session is closed. Choosing the book that is playing goes on from where it is.
- An audiobook's or episode's place now reaches the server in order: on a slow network a
  pause and a quick seek no longer leave the server, or the downloaded copy, at the older
  place. A place that couldn't be sent is kept to send later, and stopping or switching
  sends the last place at once.
- A place saved by an older version no longer sets a server back once its account is
  removed and added again.
- Editing an Audiobookshelf account's address keeps the places waiting to be sent: they
  go to the new address, unless another user signed in. A dot at the end of the host
  name is the same server. With two accounts of one user on a server, an older place no
  longer replaces a newer one, and a book playing on one account is no resume point for
  the other.
- A phone call or Siri now pauses an audiobook or podcast and saves its place. It goes on
  after the call only when iOS says it may, so the sleep timer and the end of a chapter
  wait too. When Siri starts a call, the book waits for the end of the call.
- A song that is paused, or stopped by the sleep timer, in the first second after it
  goes on keeps its place instead of starting over.
- Logins no longer reach the debug log, a shared log or an error message. The log
  names only a server's address and port; a shared log is cleaned again first, so
  lines from older versions are covered too.
- The data export hides passwords and tokens. In every address it writes (servers,
  playlists, logos and artwork), it keeps only the scheme, server and port, and the
  last part of the path when it's a stream number such as `12` or `12.ts`; any login,
  the rest of the path, the parameters and anything after `#` show as `***`. An
  address whose login can't be told from its server shows as `http://***`. Account
  user names are still exported.
- The debug log and its previous copy are always left out of backups, and a new log
  starts with its header again. Before, the crash reporter created the file first,
  so neither happened.
- The startup channel no longer replaces a song or audiobook that is already loaded,
  playing, paused or interrupted by a call, when the app opens or CarPlay connects.
- An audiobook or podcast keeps its place when it is paused, stopped, interrupted or
  sent to the background while it is still opening or jumping to another spot.
- Moving to another spot in a paused song is kept when you press play.
- Songs, audiobooks and podcasts are heard to the very end. The last second or two
  used to be cut off.
- If the next episode, or the next file of a book, can't be opened for lack of signal,
  it opens when the network is back within 5 minutes, or when you press Play once.
- Losing the connection in the middle of an episode or book no longer marks it finished
  or skips the rest. It goes on from the same place.
- Pausing in the last second of a book file or episode and pressing Play goes on with
  what comes next. After the last one, Play closes the player.
- Progress saved offline no longer sets an audiobook or episode back on the server after
  you have listened further online.
- An audiobook that has been open for long no longer signs you out of Audiobookshelf.
- Losing the network, or a server that is busy, no longer signs you out of Audiobookshelf.
- Moving to another spot in an audiobook or episode that has been open for long no longer
  stops it.
- Going on to the next episode no longer skips one that has minutes left.
- Playing an audiobook or episode again after a long pause no longer fails with an error.
- A finished download starts from the beginning when you play it again.
- What you choose in the last moments of an episode is no longer replaced by the next
  episode.
- A station that was still connecting when a call came in no longer starts during the
  call. It plays live afterwards.
- Pressing Play or LIVE during a call no longer throws away the saved audio.
- An audiobook or episode that takes long to open no longer replaces a station or song
  started in the meantime.
- "This stream couldn't be played" no longer shows for a station or song that has only
  just started to load.
- The stream quality is shown in real kbps. It was 8 times too low.
- The lock screen and CarPlay show the program title as soon as its guide arrives.
- The buffer setting changes when you let go of the slider.
- Removed redundant `NSAllowsArbitraryLoadsForMedia` from Info.plist;
  the key is not needed alongside the per-domain ATS exceptions already
  in place (ATS hygiene).
- CI test destination updated from iPhone 16 Pro to iPhone 17 Pro —
  the 16 Pro image is absent from the `macos-26` GitHub Actions runner,
  which caused all unit-test runs to fail.
- Track durations over an hour now display as `h:mm:ss` in album, genre,
  search, and playlist lists (previously overflowed as `m:ss`, e.g. `125:30`).
- CarPlay music lists now show "Failed to load" on network errors instead
  of silently appearing empty.

---

## [1.0.0] — initial release

Initial App Store release. M3U playlist and Xtream Codes IPTV providers,
CarPlay and AirPlay, time-shift buffer, EPG, SiriusXM metadata, ESPN
live scores, favorites, custom playlists, share extension.
