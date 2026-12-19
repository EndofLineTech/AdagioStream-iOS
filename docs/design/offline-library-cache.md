# Offline Music Library Data (iOS): Parity Spec

**Status:** Part A is ready for engineering. Part B is **blocked on a PO decision**.
**Bead:** parity-t68.18 (gap:ios). Size: Part A **S**, Part B **M** on iOS plus **S** on Android.
**PO decision (2026-12-18):** copy Android's behavior from a short spec and merge after review.
**Audience:** iOS engineers, QA, PO

Code was read at iOS `origin/dev` e15577c and Android `origin/main` 17470dd.
Android paths are under `app/src/main/java/com/adagiostream/android/`, and iOS
paths are under `AdagioStream/`.

---

## 1. What really works offline today

**The bead is wrong about Android.** It says Android caches the music library
for offline browsing. Android has that code and tests for it, but **no screen
uses it.** `artists()`, `albumsForArtist()` and `tracksForAlbum()`
(`service/library/MusicLibraryRepository.kt:146-176`) have no callers in the
app. The screens call the server directly
(`ui/screens/music/NavidromeLibraryViewModel.kt:209-226, 288-309, 377-399`).

| | Android | iOS |
|---|---|---|
| Server unreachable, Offline Mode off | Error and `Retry` | Error and `Retry` |
| Offline Mode on | A flat list of downloaded tracks | A list of downloaded tracks, audiobooks and episodes (`Views/Music/MusicLibraryView.swift:367-451`) |
| What is stored for music | When a track is downloaded, its artist, album and track details (`MusicLibraryRepository.kt:115-134`, called from `service/download/DownloadManager.kt:85`) | **Nothing.** The tables exist (`Services/NavidromeStore.swift:118-185`), but only tests write to them. |
| Downloaded track title and artist offline | Shown | **Missing** |
| Audiobook details | — | Stored when browsed |

**iOS bug.** Offline Mode and Settings, Downloads look up each track's title in
a table that is always empty (`MusicLibraryView.swift:484-509`,
`Views/Settings/DownloadsView.swift:202-218`). They then fall back to the
server's internal track ID. So users should see an ID instead of a song name,
and the player gets the same placeholder title. This comes from reading the
code and hasn't been checked on a device.

## 2. Part A: store details for downloaded music (straight copy)

When a music download is requested, save its details before the download starts:
1. The artist, if it isn't stored. Name from the track, else `Unknown Artist`.
2. The album, if it isn't stored. Title `Unknown Album` when unknown.
3. The track: title, artist, numbers, duration, cover ID and file type.

Save all three in one transaction, in that order, because the tables reference
each other. Never replace an existing artist or album row with the minimal one.
A failed save must not stop the download.

Do this once, inside `DownloadManager.download(track:via:)` (`:306`). Every
download button already goes through it.

**Existing downloads** have no details. When online, a track that appears in any
loaded album or playlist and is already downloaded should have its details
saved. Until then the row reads `Unknown Track` instead of an ID. The hook goes
where albums and playlists load: `ViewModels/NavidromeLibraryViewModel+AlbumDetail.swift`
(`loadTracks(for:)`) and `+Playlists.swift` (`loadPlaylist(id:)`).

**Places that show the ID today** (all change to `Unknown Track`):
`minimalTrack(from:)` (`Views/Settings/DownloadsView.swift:234`), the
`displayTitle` of `OfflineTrackRow` (`MusicLibraryView.swift:644-660`) and the
row's own `displayTitle` in `DownloadsView.swift:252`.

**States**

| State | Show |
|---|---|
| Offline Mode on, with downloads | Existing banner and list, now with the title and the artist below it |
| Offline Mode on, none | Existing `No Downloads` message, unchanged |
| Details missing | `Unknown Track` (Android would show the ID, but its details are always stored) |
| Loading or server error, Offline Mode off | Unchanged |

**Edge cases**

| Case | Behavior |
|---|---|
| Same track downloaded again | Details are updated. No duplicates. |
| Track deleted on the server | The download still plays, with its stored title |
| Download deleted | Details may stay, as on Android. They don't appear anywhere. |
| Delete All Data | Must clear these tables too. `Services/DataDeletionService.swift` doesn't clear them today. |
| Two servers using the same track ID | They would share one row, as on Android. Existing download limitation; not changed here. |

**Acceptance criteria**
- [ ] AC1: Download a track, turn on Offline Mode and airplane mode, restart: its title and artist show in Music and in Settings, Downloads.
- [ ] AC2: Now Playing and the lock screen show the same title and artist when it plays offline.
- [ ] AC3: This works from album, playlist and single-track download buttons.
- [ ] AC4: No screen shows an internal ID as a title.
- [ ] AC5: An older download gets its title after its album is opened online.
- [ ] AC6: Saving details never overwrites a fuller artist or album row and never deletes other rows.
- [ ] AC7: Delete All Data leaves no music details behind.
- [ ] AC8: Unit tests cover AC5, AC6 and a track with no artist or album.

## 3. Part B: browse the library when the server can't be reached

This is what the bead describes, but **neither app does it today**. It would be
a new feature on both, so it is a decision, not a copy. If approved, Android's
unused code already defines the rules, and iOS would follow them:
- Ask the server first. Save artists, an artist's albums and an album's tracks
  as they are viewed.
- Only when the server can't be reached or times out, show the saved copy.
  Wrong password and server errors still show as errors.
- Offline Mode stays as it is: downloads only, no network.

**Open points if approved:** how to tell users they're seeing a saved copy
(Android's code returns a flag for this, but no text exists), what happens when
they tap a song that isn't downloaded, keeping servers separate, and removing
deleted items.

## 4. Files and conflicts

Part A: `Services/DownloadManager.swift`, `Services/NavidromeStore.swift`, the
two lists above, `Services/DataDeletionService.swift`, and the album and playlist
loaders `ViewModels/NavidromeLibraryViewModel+AlbumDetail.swift` and
`+Playlists.swift` (for AC5). Part B adds the three library view models,
including the artist loader.

No change to the player, now-playing code or Settings options. Safe alongside
the time-shift and sleep-timer work. `DataDeletionService.swift` is also touched
by the widget (t68.16); those edits are small and separate.

## 5. Needs a PO decision

| # | Question | Recommendation |
|---|---|---|
| Q1 (parity-t68.27) | Should either app let people browse the library while the server is unreachable (Part B)? | **Not now.** Ship Part A, which makes iOS match what Android really does, and close t68.18. Track Part B as a feature missing on both apps. |
| Q2 (parity-t68.27) | If not, remove Android's unused code? | **Keep it** until Q1 is settled, with a note that nothing uses it. |

Part A can be built without either answer.
