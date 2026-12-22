# Sleep Timer (All Content): Parity Spec

**Status:** Spec, ready for engineering on both platforms
**Bead:** parity-t68.8
**PO decision (2026-12-18, final):** One sleep timer for **all** content (live
radio, Navidrome music, audiobooks, podcasts) on both platforms. It offers
**End of chapter** (audiobooks), **End of episode** (podcasts), and **End of
track** (music) where they apply.
**Audience:** iOS and Android engineers, QA. This spec is platform-neutral. §8
covers platform mechanics, and the user-facing outcome must match.

Code references are to iOS `origin/dev` and Android `origin/main` (Android
`origin/dev` is behind `main` and has no audiobook code).

---

## 1. Current behavior (as read from code, 2026-12-18)

| | iOS | Android |
|---|---|---|
| Sleep timer | **None.** | **Audiobooks only** (`service/audiobookshelf/SleepTimer.kt`, owned by `AudiobookPlaybackCoordinator`). UI is a `FilledTonalButton` pill and menu in `AudiobookNowPlayingSheet` (~285–345). |
| Options | — | Off, 5, 10, 15, 30, 45, 60 minutes, End of chapter (only when the book has chapters) |
| Counting | — | Counts **only while playing** (manual pause freezes it). 1 s tick. |
| Firing | — | Pauses via the normal pause path, which forces a progress sync. Holds the pause against a racing focus-regain (`focus.holdForSleep()`). No fade. |
| End of chapter | — | Targets the end of the chapter containing the playhead. Re-targets on seek (coordinator ~479). Not offered in an inter-chapter gap. |
| Content switch | — | Stop, source switch, or new book **cancels** the timer (coordinator ~896). |
| Persistence | — | In-memory only. Survives sheet close and backgrounding, not process death. |
| Pill copy | — | `Sleep timer` / `12:34` / `End of chapter`. a11y `Sleep timer off` / `Sleep timer 12:34`. |

This spec generalizes Android's model to every source and to iOS. The pure
`SleepTimer.advance` decision function is a good template for both platforms.

## 2. User stories

1. **Fall asleep to radio or music.** As a listener, I set "30 minutes" and
   playback stops on its own, gently, whatever I'm listening to.
2. **Finish the chapter or episode.** As an audiobook or podcast listener, I
   want playback to stop at the end of the current chapter or episode, not
   mid-sentence.
3. **Finish the song.** As a music listener, I want playback to stop when the
   current track ends.
4. **Keep it across what I play.** As a listener who switches from an audiobook
   to radio after setting 30 minutes, I want the timer to keep running. It's
   about me going to sleep, not about one item.
5. **See and change it.** As a listener, I can see the remaining time at a
   glance and change or cancel it.

## 3. Rules

- **One global timer** per app, independent of the playing source. Setting a
  new option replaces the old one.
- **Modes**:
  - **Countdown** (5, 10, 15, 30, 45, 60 min). Counts **only while audio is
    playing** (Android's existing choice). Manual pause, an interruption, or
    buffering freezes it.
  - **End of chapter**: audiobook with chapters. Fires when the playhead reaches
    the end of the chapter containing it.
  - **End of episode**: podcast episode. Fires at the end of the episode
    **instead of** auto-advancing (overrides `PodcastEpisodeEndBehavior`).
  - **End of track**: Navidrome library track. Fires at the end of the current
    track instead of advancing the queue.
  - Live radio gets countdown only. Radio has no reliable track boundary.
- **Firing** = **pause** (not stop), so the user can resume in the morning with
  one tap:
  - Countdown: **fade out over the final 10 s**, pause, then restore volume to its
    pre-fade level (so the next Play isn't silent).
  - End of chapter/episode/track: pause **at the boundary**, no fade. The content
    itself has ended. The next item/chapter is **not** started. The resume
    position is the start of the next chapter, or the end of the episode/track.
  - Audiobook/podcast progress syncs on fire (existing pause path).
  - **Radio**: pause **without** starting a time-shift buffer (see
    `time-shift-buffer.md` §5). Resume plays live.
- After firing, the timer is **Off**. There is no repeat or auto-rearm.
- **Speed**: countdown is real playing time, independent of 0.5×–3× speed.
  End-of-chapter accounts for speed implicitly.

## 4. Entry points

| Surface | Set / change / cancel | Shows active timer |
|---|---|---|
| **Now Playing**, all content types (radio, library, audiobook, podcast) | **Yes**: moon pill/button and menu (Android's existing pattern, now on every Now Playing layout) | Pill text = remaining time or mode |
| **Mini player** | No (too dense) | Small moon glyph when a timer is active. a11y described (§9). |
| **CarPlay / Android Auto** | No (not a driving task) | No. A running timer still fires while connected. |
| **Lock screen / notification** | No (iOS has no custom buttons; Android kept the same for parity) | No |
| **Widget (Android)** | No | No |

## 5. States and transitions

```mermaid
stateDiagram-v2
    [*] --> Off
    Off --> Countdown: choose N minutes
    Off --> EndOfItem: choose End of chapter / episode / track

    Countdown --> Countdown: tick while playing (frozen while paused/interrupted/buffering)
    Countdown --> Countdown: choose another N (restarts)
    Countdown --> Fading: 10 s remaining and playing
    Fading --> Off: fade complete → pause, restore volume
    Fading --> Countdown: user picks a new duration (volume restored)
    Fading --> Off: user picks Off (volume restored, keeps playing)

    EndOfItem --> EndOfItem: seek within item (re-target chapter end)
    EndOfItem --> Off: boundary reached → pause, no advance
    EndOfItem --> Off: content switched to a different item ("Sleep timer turned off")
    EndOfItem --> Countdown: choose N minutes

    Countdown --> Off: choose Off
    EndOfItem --> Off: choose Off
    Countdown --> Off: playback stopped (stop / car disconnect stop) or app killed
    EndOfItem --> Off: playback stopped or app killed
```

`EndOfItem` covers End of chapter, End of episode, and End of track. The menu
shows only the one that fits the current source.

## 6. Edge cases

| # | Case | Required behavior |
|---|---|---|
| S1 | **Countdown expires mid-track/chapter** | 10 s fade, pause at that position, restore volume. Audiobook/podcast progress synced. |
| S2 | **Countdown + content switch** (book → radio, radio → channel, track → track) | Timer **keeps running**. It's global. |
| S3 | **End-of-item + switch to a different item** (another book, episode, station, or manual skip to another track) | Timer turns **Off**, toast `Sleep timer turned off`. |
| S4 | **End of chapter + seek or chapter skip within the same book** | Re-target to the end of the chapter now containing the playhead (Android's existing behavior). |
| S5 | **End of chapter in an inter-chapter gap, or book with no chapters** | Option hidden (no chapters) or disabled with secondary text `Not available here` (gap). |
| S6 | **End of chapter on the last chapter** | Same as end of book. Pause at the end. |
| S7 | **End of track on the last track of the queue, or repeat-one** | Pause at the track end. Repeat-one does **not** restart the track. |
| S8 | **End of episode with auto-advance set to Next Unplayed / Sort Order** | Timer wins. Pause at the episode end, no advance. |
| S9 | **Timer fires during an interruption (call)** | Countdown is frozen while interrupted, so it cannot fire. When the interruption ends and playback auto-resumes, counting continues. |
| S10 | **Focus regain racing a fire** | Fire wins. No auto-resume after a sleep pause (Android's `holdForSleep`; iOS must mirror it by suppressing interruption auto-resume after a sleep pause). |
| S11 | **User manually pauses** | Countdown freezes. Remaining time stays visible. Play resumes counting. |
| S12 | **User stops playback** (stop button, car disconnect stop) | Timer Off. |
| S13 | **App backgrounded / screen locked** | Timer keeps running (owned by the playback service, not the UI). |
| S14 | **App killed / process death** | Timer lost, and playback is gone too. **Not persisted** across restart. Relaunch shows Off. |
| S15 | **CarPlay / Android Auto** | Running timer fires normally (fade, pause). No car UI to set it. |
| S16 | **AirPlay** (iOS) | Works unchanged (local playback routed). |
| S17 | **Chromecast** (Android) | Timer runs on the phone. Fire sends **pause** to the cast session. Fade done via the cast volume if supported, otherwise immediate pause (accepted). End-of-item uses cast position. |
| S18 | **Radio stream drops / buffering** | Countdown frozen while buffering. Resumes counting on reconnect. |
| S19 | **Radio fire + time-shift** | Pause without a buffer, status `Paused`. Play goes live. |
| S20 | **User adjusts volume during the fade** | Abort the fade at the user's chosen volume and pause at 0 s as scheduled. Restore the user's new volume. |
| S21 | **Changing timer while Fading** | Volume restored immediately, new option applied. |

## 7. UI copy

**Pill / button on Now Playing** (moon icon + text):

| Timer | Visible text |
|---|---|
| Off | `Sleep timer` |
| Countdown | Remaining time, rounded **up** to whole seconds: `29:59`, `0:42` |
| End of chapter | `End of chapter` |
| End of episode | `End of episode` |
| End of track | `End of track` |

**Menu** (title `Sleep timer`; check mark on the active option):

```
Off
5 minutes
10 minutes
15 minutes
30 minutes
45 minutes
60 minutes
End of chapter     ← audiobook with chapters only
End of episode     ← podcast only
End of track       ← library music only
```

**Toasts / snackbars** (auto-dismiss 3 s):

| Event | Text |
|---|---|
| Countdown set | `Sleep timer set for 30 minutes` |
| End-of-item set | `Playback will pause at the end of this chapter` / `…of this episode` / `…of this track` |
| Set to Off by user | `Sleep timer off` |
| End-of-item cancelled by content switch (S3) | `Sleep timer turned off` |
| Fired | *(none: listener is asleep. Paused state is the feedback.)* |

## 8. Per-platform notes

**Shared**
- Move the timer out of the audiobook coordinator into a **source-agnostic
  owner** next to the player (Android: alongside `VLCPlayerWrapper` /
  `AudioPlaybackService`; iOS: alongside `AudioPlayerService`). It reads
  "is playing" and "current item boundary" from the player for every source.
  Keep the pure `advance(timer, elapsed, playing, position)` shape for tests.

**iOS**
- New feature. Menu uses SwiftUI `Menu` with a moon (`moon.zzz`) label on every
  Now Playing mode (radio, library, audiobook).
- Fade: ramp the output volume (amem bridge / `AudioOutput` gain), not
  `MPVolumeView`. System volume must not change.
- Suppress interruption auto-resume after a sleep fire (S10). The pause path
  bumps `playbackGeneration`, which already cancels scheduled restarts. Verify
  that it covers the secondary-audio `.end` hint.
- Radio fire must call a pause variant that does **not** start time-shift capture.

**Android**
- Generalize `SleepTimer` (add `EndOfEpisode`, `EndOfTrack`, `Fading`). Move the
  `SleepTimerMenu` composable to a shared component used by `NowPlayingSheet`
  (radio), the library sheet, and `AudiobookNowPlayingSheet`.
- Drop the "source switch cancels" rule (coordinator ~896) for countdown. Keep
  it for end-of-item (S3).
- Fade via `MediaPlayer.setVolume` ramp (VLC), not `AudioManager` stream volume.
- `pauseAudiobook(libraryItemId)` and `holdForSleep()` generalize to a
  `sleepPause()` for any source.

## 9. Accessibility

- Pill label: `Sleep timer, off` / `Sleep timer, 30 minutes remaining` (rounded
  **up** to whole minutes for speech; under 1 minute: `less than a minute
  remaining`) / `Sleep timer, end of chapter`. Button role, 44 pt / 48 dp target.
  Don't speak the per-second countdown, and don't make the label a live region.
- Menu items: selected state exposed (`Selected` trait / `selected` semantics),
  not just the check-mark glyph.
- Announce the toasts (VoiceOver `.announcement`, TalkBack
  `announceForAccessibility` / polite live region): set, off, cancelled-by-switch.
- No announcement on fire (the listener is asleep, and speech would wake them).
- Mini-player moon glyph: a11y label appended to the mini player's description:
  `Sleep timer on`.
- Dynamic Type / font scale: the pill text must not truncate `End of episode`
  at the largest accessibility size. Wrap or drop the icon.

## 10. Acceptance criteria

Run each on iOS **and** Android, for every source listed.

- [ ] AC1: Sleep timer pill visible on Now Playing for radio, library track, audiobook, and podcast.
- [ ] AC2: Menu shows Off + 6 durations on every source. `End of chapter` only for chaptered audiobooks, `End of episode` only for podcasts, `End of track` only for library music, none for radio.
- [ ] AC3: Set 5 minutes, playing. Pill counts down `4:59…`. At 0:10 the volume fades smoothly, and at 0:00 playback is **paused** (not stopped) and the volume restored. Pressing play resumes at audible volume.
- [ ] AC4: Countdown freezes during manual pause and during a phone call. It resumes counting on play.
- [ ] AC5: Set 30 minutes on an audiobook, switch to radio. Timer keeps counting and fires on radio.
- [ ] AC6: Radio fire: status `Paused`, no time-shift capture, play goes live.
- [ ] AC7: End of chapter: pauses within 1 s of the chapter end, does not start the next chapter. Resume starts at the next chapter.
- [ ] AC8: End of chapter, then seek into a later chapter. Fires at the end of *that* chapter.
- [ ] AC9: End of episode with auto-advance on: pauses at the episode end, no next episode.
- [ ] AC10: End of track with a queue and repeat-one: pauses at the track end, nothing restarts or advances.
- [ ] AC11: End-of-item set, then play a different book/episode/track/station. Timer Off, `Sleep timer turned off` toast.
- [ ] AC12: Choosing a new option replaces the old. Choosing Off cancels with the `Sleep timer off` toast.
- [ ] AC13: Mini player shows a moon glyph while a timer is active, with nothing when off.
- [ ] AC14: Lock the device or background the app. Timer still fires on time.
- [ ] AC15: Force-kill the app with a timer set, then relaunch. Timer Off.
- [ ] AC16: CarPlay/Android Auto connected: timer set on the phone fires (fade, pause). No auto-resume afterwards.
- [ ] AC17: Interruption ending right after a fire does not auto-resume playback.
- [ ] AC18: iOS AirPlay and Android Chromecast: timer fires and pauses the remote playback.
- [ ] AC19: Audiobook/podcast progress after a fire matches the paused position on the server.
- [ ] AC20: VoiceOver/TalkBack read the pill per §9 (minutes, not seconds). Set/off/cancel toasts are announced. Fire is silent. Menu selection state is spoken.
- [ ] AC21: Copy matches §7 exactly on both platforms.

## 11. Open questions for PO

| # | Question | Proposed default |
|---|---|---|
| Q1 | Fade-out on countdown expiry, and how long? | **Yes, 10 s** linear fade, countdown only (end-of-item pauses at the natural boundary). |
| Q2 | Expose set/cancel in CarPlay/Android Auto or the lock screen/notification? | **No.** Phone Now Playing only. It isn't a driving task, and iOS can't add custom lock-screen buttons. |
| Q3 | Should a countdown survive a content switch? (Android today cancels.) | **Yes, survives.** "One timer for all content" means it's about the listener, not the item. End-of-item timers cancel on switch. |
| Q4 | Custom duration or "+5 min / shake to extend"? | **No for v1.** Re-pick a duration to extend. |

## 12. Settled while building

Where the sections above were silent. The same on both platforms, unless a
point names one.

- A countdown counts sound that has come out. Time spent paused, interrupted,
  buffering or asleep never counts, however late the next check is. A playback
  error freezes it as well.
- Pausing during the fade and playing again goes on with the fade. Choosing
  another **station** during the fade ends it: the new one plays at full volume
  and still pauses at 0. If a track or episode follows by itself, the fade goes on.
- After an end-of-item fire, play does what would have followed: the next item,
  or the same track again with repeat-one. If nothing is left, it closes the
  player, as the end of the last item does without a timer. A finished episode is
  auto-deleted at that play, not at the fire.
- Seeking into a gap between chapters turns End of chapter off, with
  `Sleep timer turned off`. Reordering the queue keeps End of track.
- From one hour, the pill shows `1:00:00`. Speech uses the singular `1 minute
  remaining`.
- Only the listener's own play starts sound after a fire. The startup station
  starts only when nothing is loaded, playing, paused or waiting for a call to end.
- iOS: a fire in the last second of a file counts as its end, so that the saved
  position can be opened again.
- iOS: End of chapter follows the player's position, which can be up to 0.4 s
  behind what is heard (1× speed).
- Until a book or episode plays from its place (it is opening, or a seek is under
  way), that place is its position, for the menu and the timer as for what is
  shown and saved.
