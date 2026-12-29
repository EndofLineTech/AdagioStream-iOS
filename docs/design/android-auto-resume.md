# Resume When the Car Reconnects (Android Auto): Parity Spec

**Status:** Spec, ready for engineering **after** the time-shift and sleep-timer branches merge
**Bead:** parity-t68.14 (gap:android). Size: **M**. The setting and rules are a straight copy. Android needs a car check and a wider "last played" record first.
**PO decision (2026-12-18):** copy CarPlay's behavior from a short spec and merge after review.
**Audience:** Android engineers, QA

Code was read at iOS `origin/dev` e15577c, Android `origin/main` 17470dd, and
the open Android branch `feat/6ir-time-shift-buffer`. Android paths are under
`app/src/main/java/com/adagiostream/android/`, and iOS paths are under
`AdagioStream/`.

---

## 1. What CarPlay does today

**Setting** (`Views/Settings/PlaybackSettingsView.swift:71-93`): `On Reconnect`
is `Off` (default), `Last Played` or `Specific Station`. The last one adds a
`Station` row that opens a searchable channel picker.

**Behavior** (`CarPlay/CarPlayTemplateManager.swift:455-737`):
- Tries once per car connection, after the channel list has loaded.
- The startup channel, if one is set and found, is tried first and wins.
- Does nothing if anything is already playing, if a call or other interruption
  is in progress, or if the target no longer exists. It shows no message.
- Last Played covers channels, music tracks, audiobooks and podcast episodes.
  Books and episodes fall back to their downloads.
- Playback starts without opening Now Playing.

**[ADR 0003](../adr/0003-carplay-no-auto-resume-on-reconnect.md) still applies.** Not resuming
by default is a deliberate driver-safety choice that only the PO may change.
This setting is opt-in and stays `Off` by default, so it respects the ADR.

## 2. What Android does today

| | Behavior | Code |
|---|---|---|
| Setting | None | — |
| On connect | If no channel is current, plays the startup channel, for **any** controller that connects, not only a car | `service/player/AudioPlaybackService.kt:660-681` |
| Resume | When a controller asks to play with nothing loaded, resumes the last item | `:917-973`, `ResumptionPolicy.kt` |
| Last-played record | Channels and music tracks only (with queue and position) | `service/persistence/LastPlayed.kt` |
| Audiobooks, podcasts | Not recorded. After a book, "last played" is still the earlier channel or track. | same |
| Car check | None on `main`. The time-shift branch adds one (`checkCarConnection`). | branch `feat/6ir-time-shift-buffer` |

**Bug:** the connect check looks only at the current *channel*, which is empty
while music or a book plays (`VLCPlayerWrapper.kt:814, 892`). If a startup
channel is set, connecting a controller can replace the book with radio.

iOS has the same flaw for its startup channel: `attemptStartupStream()`
(`CarPlayTemplateManager.swift:455-462`) also checks only the current channel.
Its newer resume check is correct (`hasActivePlayback`). File an iOS bug.

## 3. What Android should do

**Setting.** In Settings, Playback, after `Startup Stream`:

| Element | Copy |
|---|---|
| Section title | `Android Auto` |
| Picker | `On Reconnect` |
| Options | `Off`, `Last Played`, `Specific Station` |
| Row for Specific Station | `Station`, showing the channel name or `Choose…` |
| Picker sheet | Title `Choose Station`, first row `None`, search `Search channels`, account name under each channel, `Cancel` |
| Footer | `Choose what plays when Android Auto reconnects. Off (default) preserves today's behavior — nothing auto-resumes. "Last Played" resumes whatever played most recently. "Specific Station" always resumes the channel you choose; if it's no longer available, playback simply doesn't start.` |

The footer is iOS's text with the product name changed and "whatever channel
played" shortened to "whatever played", because books and tracks resume too.

**Rules.** Copy the iOS decision function (`carPlayResumeDecision`) as a pure
function with the same inputs:
1. Try once per car connection, when the phone goes from not connected to
   connected. Use the time-shift branch's car check; don't write a second one.
2. Wait for the first channel load.
3. If a startup channel is set and found, it wins.
4. Do nothing if any radio, music, book or episode is playing or paused with
   something loaded, if another app holds audio for a call, or if the target is
   missing or hidden.
5. Radio resumes live. Books and episodes resume at their saved position, and
   from their download when offline.
6. Music resumes with its queue and position, as Android already does. iOS
   resumes only the one track. Keep Android's behavior.

**Last-played record.** Add audiobook and podcast episode types to `LastPlayed`
and save them when playback starts. Old saved records must still load. Start
them with the existing `AudiobookPlaybackLauncher` and `PodcastPlaybackLauncher`.
This also makes lock-screen and Bluetooth resume correct after a book.

## 4. Edge cases

| Case | Behavior |
|---|---|
| A phone app, watch or Bluetooth device connects, not a car | No auto-resume |
| Auto connects more than once for one drive | One attempt |
| Cable wobble | A new connection, so a new attempt, as on iOS |
| User starts something while the target is loading | The user's choice wins. Check again just before playing. |
| Offline, target is radio or music that isn't downloaded | The normal playback error |
| Account deleted or channel hidden since it was chosen | Nothing plays and the setting is kept |
| App process was not running | Works the same once the service starts |
| Sleep timer paused playback, then the car reconnects | The item stays paused and nothing starts by itself. The sleep timer was a deliberate stop (rule 4). |

## 5. Acceptance criteria

- [ ] AC1: A new or updated install has `Off`, and connecting to a car starts nothing unless a startup channel is set.
- [ ] AC2: `Last Played` resumes a channel, a music track, a book and an episode.
- [ ] AC3: `Specific Station` plays the chosen channel every time, and nothing if it is gone.
- [ ] AC4: Connecting while music, a book or radio is playing never replaces it.
- [ ] AC5: Connecting a watch, Bluetooth headset or the app itself never triggers this setting.
- [ ] AC6: There is at most one attempt per connection.
- [ ] AC7: Settings saved by an earlier version load without loss.
- [ ] AC8: Unit tests cover the full decision table, like the iOS tests.
- [ ] AC9: Checked with the Android Auto test head unit and one real car.

## 6. Files and conflicts

`service/player/AudioPlaybackService.kt`, `service/player/ResumptionPolicy.kt`,
`service/persistence/LastPlayed.kt`, `service/persistence/PersistenceService.kt`,
`model/AppSettings.kt`, `ui/screens/settings/SettingsScreen.kt` and its view model.

**Conflicts with both branches in progress.** Time-shift rewrites parts of
`AudioPlaybackService.kt` and owns the car check this needs. The sleep timer
changes player state. Start after both merge.

**Assumption:** the car check reports Android Auto reliably in a real car. The
branch builds it on the public `CarConnection` protocol. It hasn't been tested
for this use.

## 7. Needs a PO decision

| # | Question | Recommendation |
|---|---|---|
| Q1 (parity-t68.24) | Today the startup channel plays when **any** controller connects and nothing is on the radio, even over a playing book. Change it? | **Yes.** Fix the book case now as a bug, and limit the auto-play to cars. The second part changes behavior some users may rely on, so it needs your OK. |
| Q2 (parity-t68.25) | Leaving the car stops playback on iOS. On Android, the time-shift branch stops it only for delayed radio. Match iOS for everything? | **Ask separately.** It isn't needed for this setting. I recommend matching iOS, because ADR 0003 gives the safety reasons. |

The setting can be built without either answer. Only the "replaces a book" bug
must be fixed with it (AC4).
