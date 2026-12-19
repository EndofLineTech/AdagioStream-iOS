# Adagio Stream

A feature-rich audio streaming app for iOS. Connect IPTV providers and Navidrome music
libraries, browse and search your content, and listen with CarPlay, AirPlay, and
background playback support.

## Features

### IPTV streaming (M3U / Xtream Codes)

- **Multi-Provider Support** — Connect M3U playlists and Xtream Codes providers simultaneously
- **Channel Groups** — Organize, enable/disable, and favorite groups with custom sort order
- **EPG** — Electronic program guide integration for both M3U and Xtream Codes
- **SiriusXM Metadata** — Automatic track detection with song title, artist, and artwork via xmplaylist.com
- **Live Sports Scores** — Real-time NFL, MLB, NBA, and NHL scores from ESPN on matched channels
- **Loved Songs** — Love tracks you hear on SiriusXM channels to keep them in your Loved list
- **Custom Playlists** — Create and share custom channel playlists

### Navidrome music library (Subsonic API)

- **Music Library** — Browse artists, albums, and genres with cover art from a Navidrome server
- **Search** — Full-text search across artists, albums, and songs
- **Queue Playback** — Next/previous, auto-advance, shuffle, and repeat; lock-screen scrubber
- **Playlists** — Browse, play, create, rename, delete, and edit track lists
- **Scrobble** — Automatically report plays to the Navidrome server
- **Stars and Ratings** — Star/unstar tracks and set ratings; starred indicator in browse rows
- **Offline Downloads** — Background downloads with byte-range resume; local-first playback
- **Offline Mode** — Falls back to downloaded library when the server is unreachable

### Platform

- **CarPlay** — Full channel and music library browsing, now-playing controls, Up Next queue
- **AirPlay** — Stream to any AirPlay-compatible device
- **Time-Shift Buffer** — Seamless audio continuity during phone calls and interruptions with skip-to-live
- **Favorites** — Favorited channels pin to the top of the Live tab for quick access
- **Share Extension** — Import provider URLs directly from the share sheet
- **Privacy First** — Zero analytics, zero tracking, all data stored locally on device
- **GDPR Compliant** — Export your data, delete all data, in-app privacy policy

## Requirements

- iOS 17.0+
- Xcode 26.0+ (required — project uses iOS 26 Liquid Glass APIs gated by `#available`)
- Swift 5.9

## Setup

This project uses [XcodeGen](https://github.com/yonaskolb/XcodeGen) for project configuration and [beads](https://github.com/MotWakorb/beads) for issue tracking.

```bash
# Install XcodeGen if needed
brew install xcodegen

# Fetch VLCKit binaries from VideoLAN (checksum-verified, git-ignored; required before building)
./scripts/fetch-vlckit.sh

# Generate Xcode project
xcodegen generate

# Set up beads issue tracking
chmod 700 .beads
bd bootstrap
bd import
bd hooks install
```

## Building, Testing, Versioning

Standard iOS build via `xcodebuild`, unit tests via `xcodebuild test`, and version bumps
in `project.yml` followed by `xcodegen generate`. The exact commands are kept in one place
to avoid drift — see the **Building**, **Testing**, and **Versioning** sections of
[CLAUDE.md](CLAUDE.md).

## Project Structure

```
AdagioStream/
├── Models/           Data structures (Provider, Channel, NavidromeModels, etc.)
├── Services/         Business logic
│   ├── Audio/        AVAudioEngine + VLCAudioCallbackBridge (amem PCM pipeline)
│   ├── AudioPlayerService.swift (+6 extension files)  See ADR 0005
│   ├── NavidromeAPI.swift      Subsonic REST client
│   ├── NavidromeStore.swift    GRDB SQLite library + download index
│   ├── SubsonicAuth.swift      Token + salt MD5 authentication
│   ├── DownloadManager.swift   Background URLSession downloads + byte-range resume
│   └── ...                     ProviderManager, ESPN, SXM, EPG, etc.
├── ViewModels/       MVVM view state management
├── Views/            SwiftUI interface (Channels, Music, Player, SavedSongs,
│                     CustomPlaylists, EPG, Provider, Settings, Setup, Components)
├── CarPlay/          CarPlay scene and template manager
├── Utilities/        Constants, extensions, helpers
└── Resources/        Licenses, assets
docs/adr/             Architecture Decision Records
AdagioStreamWidget/   Lock screen and Live Activity widget
ShareExtension/       URL share sheet handler
```

## Shared components

Reach for these before hand-rolling the equivalent — each replaced 3+ drifted
copies during the 2026-07-08 redundancy remediation (`beads_mobilemusic-t96`):

- **`LoadableContent`** (`Views/Music/LoadableContent.swift`) — the
  loading/empty/error/loaded switch for async list screens. Use it for any
  new browse screen instead of hand-rolling the state switch; supply only
  the per-screen strings/icon and the loaded content.
- **`TrackRowView`** (`Views/Music/TrackRowView.swift`) — the unified track
  row. Optional slots (`leading` style, star, download, inline play button)
  cover album/playlist/genre row variants; add a new slot rather than a new
  row type.
- **`Int.durationString`** (`Utilities/Extensions.swift`) — the one
  track-duration formatter. Formats `m:ss`, rolling over to `h:mm:ss` past an
  hour. Never hand-roll `m:ss` again — the prior 4 copies had no hour
  rollover.
- **`URL.redactedForLog`** (`Utilities/Extensions.swift`) — redacts both
  Xtream (path + `username`/`password`) and Subsonic (`u`/`p`/`t`/`s` query
  params) credential shapes. Always use it when logging a provider URL.
- **`RetryOnServerError`** (`Utilities/Extensions.swift`) + an injectable
  `retryDelay: Duration` parameter on `NavidromeAPI`/`XtreamCodesAPI` — the
  shared retry-once-on-5xx gate. Tests construct the client with `retryDelay:
  .zero` to skip the real sleep.
- **`Constants.AppGroup`** (`Constants.swift`) — the app-group identifier
  (`identifier`) and shared-defaults key (`pendingSharedURLsKey`) used to hand
  off shared URLs to `ShareExtension`. `Constants.swift` is included in
  ShareExtension's `sources:` in `project.yml` for exactly this.
- **Reconnect-in-flight guard** (`claimReconnectGuard`/`releaseReconnectGuard`
  in `AudioPlayerService+Reconnect.swift`) — any new reconnect/retry path
  must claim the guard before acting and release it (typically via `defer`)
  rather than firing independently; this is what keeps the path monitor,
  deferred reconnect, and probe-and-retry from tearing down the VLC player
  concurrently.
- **`AdagioStreamTests/TestSupport/`** — `TrackFixtures.swift`
  (`makeTrack(...)`, `makeInMemoryNavidromeStore()`) and
  `MockURLProtocolHandler.swift` (network-stub harness for injected
  `URLSession`s). New tests should use these instead of a local duplicate.

## Dependencies

- **[VLCKit](https://code.videolan.org/videolan/VLCKit)** (MobileVLCKit 3.7.5 on iOS, TVVLCKit 3.7.4 on tvOS) — LibVLC-based audio playback, fetched from VideoLAN at build time by `scripts/fetch-vlckit.sh` into the local `Packages/VLCKitSPM` package (see [ADR 0006](docs/adr/0006-fetch-official-vlckit-binaries-at-build-time.md))
- **[GRDB.swift](https://github.com/groue/GRDB.swift)** v6.29.3 — SQLite persistence for the Navidrome library and download index

No third-party analytics, crash reporting, or advertising SDKs.

## Privacy

Adagio Stream does not collect, store, or transmit any personal data. See [PRIVACY_POLICY.md](PRIVACY_POLICY.md) for full details.

- No analytics or telemetry
- No advertising
- No device identifiers or tracking
- All data stored locally on device in the iOS Keychain and app sandbox
- Debug logs automatically redact credentials
- GDPR compliant with data export and deletion controls

## License

Adagio Stream is licensed under the **GNU Affero General Public License v3.0** (AGPL-3.0), with an additional permission under section 7 allowing distribution through Apple's App Store. See [LICENSE](LICENSE) for the full text.

Copyright (C) 2026 End of Line Technologies
