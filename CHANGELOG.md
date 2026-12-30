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

- **CarPlay Downloads** — A Downloads list in CarPlay plays your downloaded audiobooks
  and podcast episodes, also offline. Each row names its account and the author or show.
  New downloads keep their cover, and older downloads get theirs on the next launch. (#94, #117)
- **Choose during a call** — A station, song, book or episode chosen during a call is
  selected at once and shows "Starts after your call"; it starts when the call ends. Only
  the last choice starts, and Pause or Stop cancels it. A choice that was still opening
  when the call came in also starts after the call. (#96, #124)
- **Play reopens what you played last** — Pressing Play with nothing loaded (lock screen,
  Control Center, headphones, CarPlay, the widget or Siri) reopens the last item. A song
  comes back in its queue at its place, offline too when it's downloaded. A finished book
  or episode doesn't start again by itself. (#137, #154)
- **Chapters and Stop on book Now Playing** — A Chapters button lists the chapters of an
  audiobook or episode and jumps to the one you tap. A Stop button ends playback and
  keeps your place. (#131)
- **Books on the lock screen and in CarPlay** — Scrub through an audiobook or episode from
  the lock screen. The line under the title shows messages such as "Starts after your
  call", and CarPlay has a speed button that steps from 0.75x to 3x. (#133)
- **Book progress on the detail screen** — A bar with "N% listened" or "Finished". (#134)
- **Rename server playlists from the list** — Swipe a Navidrome playlist to rename it, next
  to Delete. The playlist screen also has Delete Playlist. (#108, #114)
- **Accounts gone from iCloud** — When your account list was removed from iCloud but this
  device still has accounts, the app asks whether to keep them here or remove them. (#136)
- **Start over with accounts only** — When the saved accounts can't be read at all, the app
  offers to set them aside and start over, instead of refusing every new account. (#104)
- **Login warning when sharing** — Share as M3U asks "Share with Logins?" before sharing a
  file that includes your stream logins. (#99)
- **Share text with a stream link** — The share extension now takes plain text too. The
  words around the link become its name, leaving out any login. Sharing several links shows
  "More than one link", and a share with no link explains what to share. (#126, #148)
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

- Delete All My Data now also removes downloads, and first tries to send audiobook progress
  that hasn't reached the server. If a step fails, it says "Some of your data could not be
  deleted. Try again." with Retry, instead of reporting success. (#101, #106, #118)
- Deleting an Audiobookshelf account also removes its downloaded audiobooks and episodes
  from this device, and the confirmation says so. (#130)
- The startup channel plays only when CarPlay connects, no longer when the app opens on
  the phone. In the car it starts within 20 seconds of connecting or not at all, and never
  during a call. (#95, #103, #106)
- Settings → Downloads lists audiobook and episode downloads in every state, not only
  finished ones, each with its size and its account's name. Storage Used now counts them
  and their covers. (#110, #117, #125)
- Favourites belong to one account. Two accounts with the same login no longer share
  favourites, and each account's channels are listed. (#111)
- A custom playlist copy of a channel shares that channel's star in Favorites. Other
  copies of the same stream each get their own row, and un-starring one leaves the
  rest. (#116, #122, #128)
- A channel in two custom playlists shows in each of them, in the Live list, Guide and
  CarPlay. The grouping setting's heading is now "Channel Grouping". (#139)
- Hiding a group hides only the provider's channels; your own channels in a group of the
  same name stay. A group with only your own channels can't be hidden. (#109)
- Channels sort without their sort prefixes on the Live list, Guide and CarPlay, and a
  prefix change resorts them at once. "Clean up channel names" also removes prefixes such
  as "5204 - " and "101. ", while names like "24.7 News" stay as they are. (#131, #134, #144)
- When one account fails to load, the other accounts' channels show while it is tried
  again. (#140)
- Favourites, last played, playlist entries and the startup channel for M3U channels
  without a guide ID now survive a change of login in the playlist address. (#98)
- A live station that drops after playing now shows Buffering and reconnects by itself,
  up to 5 times, then shows why it stopped. (#138, #150)
- When the next episode can't be opened, it shows Buffering and is tried again for up to
  5 minutes, then shows "Couldn't open the next item"; Play tries again. The same goes for
  a book or episode you pick after an episode has ended. (#107, #112)
- Pausing a book or episode you picked while it is still opening keeps your choice: the
  next Play opens it. (#123)
- A saved place within 10 seconds of the end starts the book over, and a book or episode
  counts as finished within 10 seconds of its end everywhere. Listening time sent to the
  server is real time, without skipped parts. (#93, #132)
- An audiobook or episode opened offline starts from the newest place, whether that was
  heard here, queued, or shown by the server. (#141)
- Sports scores replace the SiriusXM song only while the game is live and "prefer live
  scores" is on. (#131)
- Up Next can't be reordered while shuffle is on. (#131)
- Offline mode reads "Downloads only. Streaming a track that isn't downloaded still uses
  the network." A library song that fails shows "This stream couldn't be played." or
  "Playback error" and stops there. The buffer can be set from 2 to 15 seconds (1 to 15 on
  Apple TV). (#90)
- Export My Data is shorter and holds no addresses: accounts, favourites, saved songs and
  custom playlists only. Account names that look like a login show as the account type,
  and a deleted account's favourite groups are left out. (#102, #134, #144)
- Audiobookshelf sign-in tokens now stay on each device and no longer sync through iCloud.
  Other devices sign in again once: password accounts by themselves, single sign-on
  accounts with one sign-in. On Apple TV a single sign-on account needs a username and
  password. The privacy text describes what syncs. (#156)
- Audiobookshelf sign-in and connection errors show fixed text, such as "Cannot reach the
  server. Check your network and server address." (#153)
- New Group in Add to Playlist and in the share sheet also adds the item to the new
  group. (#121)
- Server playlists: a playlist changed elsewhere shows "The playlist changed. It has been
  reloaded.", a failed refresh keeps the list on screen, and the delete dialog reads
  "Delete Playlist?". Rename is off for an unchanged name. (#108, #114)
- While a station is connecting, the play/pause button shows and says Pause, as a tap
  cancels the start (player, mini player, Apple TV, VoiceOver).
- CarPlay now-playing controls extended with shuffle/repeat buttons for
  music playback (IPTV radio controls unchanged).
- `PinnedURLSession` renamed to `APISession` — the class does not pin
  certificates; the old name was misleading (ATS hygiene).
- Internal redundancy cleanup across views and services (no user-visible
  change).

### Fixed

- Logins and Audiobookshelf tokens are no longer kept in the on-disk web cache; the old
  cache is deleted once. Audiobookshelf covers no longer carry the token in their
  address. (#119, #120)
- Unsent audiobook progress no longer sets the server back after you listened further, or
  marked the book finished, on another device, even when the app was suspended for days.
  Progress for a book you can't open right now waits instead of being lost. (#97, #113,
  #127, #145)
- An episode opens at the place you last heard it, also offline or from a list that shows
  an older place. An episode downloaded partway through starts offline where you
  were. (#129, #143)
- A downloaded book played offline no longer starts at another user's place. (#88)
- A paused book or episode resumes from exactly where it was paused. (#85)
- Moving to another spot, or chapter, of a paused book that is in another file no longer
  starts playback. (#152)
- A streamed book or episode whose connection goes quiet, such as from Wi-Fi to cellular,
  no longer sits on Buffering: it goes on by itself, or shows "The connection was lost"
  and goes on when the network is back. (#157)
- After an Audiobookshelf account switch, the Library shows the new account's books,
  podcasts and downloads without a relaunch. (#155)
- Unplugging headphones or losing Bluetooth now pauses, with no sound from the phone
  speaker in between. (#93, #105)
- A song stays paused at its place when another app takes over the sound. (#100)
- The spinner no longer comes back under a playback error, and Play shows. (#150)
- The station's song title stays shown after Back to live or a resume. (#146)
- Back to live stays shown when the network comes back. (#93)
- In CarPlay, what you pick, pause or stop, or a call, always wins over the reconnect
  resume. Next or previous after a book ends no longer restarts an old station, and a book
  from a removed account says "This account was removed." (#83, #103)
- A saved 2-second buffer is no longer reset to 5 seconds at every launch. (#90)
- Clear All Downloads for music no longer stops audiobook and episode downloads. (#151)
- A download that finishes during Delete All My Data no longer comes back. (#101)
- Add to Playlist, the playlist pop-up and the share sheet say saved only once the change
  is stored. A failure shows in the sheet, which stays open. (#115, #159)
- On a server playlist, Remove is disabled while a removal runs, instead of doing
  nothing. (#158)
- A login written in escaped text is now hidden in the debug log. (#95)
- Searching for a saved song uses "artist title". (#95)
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
