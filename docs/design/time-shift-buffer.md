# Time-Shift Buffer (Live Radio Pause & Interruption Catch-Up): Parity Spec

**Status:** Spec, ready for engineering on both platforms
**Bead:** parity-t68.1
**PO decision (2026-12-18, final):** Both triggers on both platforms. Buffer
when the user pauses live radio **and** during interruptions (calls, audio-focus
loss), up to **120 s**. Resume plays from the buffer. The LIVE pill/button jumps
to live.
**Audience:** iOS and Android engineers, QA. This spec is platform-neutral. Where
native conventions differ, the per-platform notes in §8 say how, and the
user-facing outcome is the same.

Code references are to iOS `origin/dev` and Android `origin/main` (Android
`origin/dev` is behind `main` and has no audiobook code). Re-check them with
`grep` before editing, because line numbers drift.

---

## 1. Current behavior (as read from code, 2026-12-18)

> **Discrepancy with the PO brief.** The brief says "iOS = user-pause only;
> Android = focus-loss only". The code says something different. The
> parity target in this spec stays the same either way, but the engineering
> gap per platform differs from what the brief implies.

| | iOS | Android |
|---|---|---|
| **User pause on live radio** | **No buffer.** `pause()` calls `timeShiftBuffer.cancelAndCleanup()` and stops VLC (`AudioPlayerService.swift` ~965). Resume rejoins live. | **VLC native pause**, with no capture file and no cap (`VLCPlayerWrapper.pause()` ~957). `resumeLocal()` adds the paused wall-clock time to `timeShiftMs`, so the LIVE button shows. How much audio actually survives depends on the server and socket. Long pauses usually end in a dropped stream. |
| **Interruption** | Captures **only** for a long interruption (longer than the VLC cache, `+Interruption.swift` ~300–325), and only if the interruption is ≤ 30 s old. Cap is 120 s (`Constants.TimeShift.maxDuration`), capped by **stopping**, not rolling. On resume it plays the buffer while a continuation capture chains, so playback stays continuously behind live. | Captures on `AUDIOFOCUS_LOSS_TRANSIENT` (`VLCPlayerWrapper` ~580–600). Cap is **30 min** (`TimeShiftBuffer.maxDurationMs`). No continuation: when the buffer ends, it **jumps to live** (~481–490), which skips whatever aired while the buffer played. Permanent `AUDIOFOCUS_LOSS` stops playback and discards. |
| **Status copy** | `Catching up · 45s behind` (orange dot) | `Catching up...` |
| **LIVE control** | Now Playing pill (~176–198) and mini-player pill. a11y "Skip to live". CarPlay `forward.end.fill` button. | Now Playing `TextButton "LIVE"` (~339) and mini-player LIVE. `SEEK_TO_LIVE` session command is registered but **not** in the notification/Android Auto custom layout. No a11y label beyond the text. |
| **Casting** | AirPlay: local decode, so it works. | Chromecast: `pause()` routes to `castManager.pause()`. No buffer. |

## 2. User stories

1. **Pause and resume.** As a listener, I pause live radio (doorbell, a
   conversation). When I press play I want to hear what I missed, from where I
   paused, not whatever is airing now.
2. **Interruption.** As a listener, when a phone call, voice assistant, or
   another app's non-duckable audio interrupts radio, I want the station to
   pick up where it was cut off when the interruption ends.
3. **Back to live.** As a listener who is behind live, I want one obvious control
   that jumps me to the live broadcast (for a game score or a breaking-news
   moment).
4. **Know where I am.** As a listener, I want to see (or hear, with VoiceOver or
   TalkBack) whether I'm live or behind, and by how much.
5. **Car.** As a driver on CarPlay or Android Auto, I want the same behavior,
   including a LIVE control on the car screen.

## 3. Definitions and rules

- **Delay**: how far playback is behind the live edge. **Delay never exceeds
  120 s.** It is the single invariant of this feature.
  It is the sum of the pauses since the listener was last live, so ordinary
  live listening is 0 and a 30 s pause reads `0:30`. The audio itself is always
  a little older than that by the player's normal buffering.
- **Buffer**: the station's audio, kept from the moment of pause or
  interruption. It is a **rolling 120 s window** (plus the player's normal
  buffering). Once full, the oldest audio is dropped so the buffer always holds
  the most recent ≤ 120 s.
- **Resume** starts at the **oldest buffered point**:
  - paused or interrupted ≤ 120 s: resumes exactly where it stopped (no audio lost);
  - longer than 120 s: resumes 120 s behind live. The audio between the pause
    point and (now − 120 s) is lost. That is acceptable and matches DVR
    convention.
- **After resume, playback stays continuously behind live.** It never silently jumps forward when a buffer
  segment ends. Only **LIVE**, a channel change, or a stream failure (§6)
  returns the listener to live.
- **Pausing again while behind live** keeps the rolling window going. Delay grows
  until it hits 120 s, then holds there.
- **Applies to live radio only** (`.radio` / `PlaybackSource.Radio`). Library
  music, audiobooks, and podcasts already pause and resume in place and are
  unaffected.
- **Ducking** (navigation prompts, `CAN_DUCK`) is not an interruption and does
  not start a buffer. Volume lowers and playback continues live.
- **Capture idle limit**: if paused for more than **15 minutes** (see Q2),
  capture stops and the buffer is discarded. Resume then joins live. This bounds
  data and battery use.

### How pausing works

The app opens the station itself and feeds the player. Pausing pauses the
player, which keeps the audio it has already fetched, while the app goes on
receiving. **No audio is lost or repeated, however short the pause**, and there
is only ever one connection to the station.

| Situation | Behavior |
|---|---|
| Play, delay ≤ 120 s | The player continues at the next sample |
| Play, delay would exceed 120 s | Continues 120 s behind live |
| Pause before anything was heard | Plain `Paused`; play is live |
| LIVE | Discard the buffer and reconnect |

While live, only unplayed audio and a few seconds before it are held, in memory.
Storage is used once the delay reaches 2 s, until the listener is live again. It
holds at most 128 MB, two minutes at about 8 Mbps; a faster stream keeps less time.

### Which stations

- **Buffered:** MP3, MP2, AAC and MPEG-TS streams, and unencrypted HLS of those
  with one quality level.
- **Played directly, as before this feature:** everything else, including **HLS
  with several quality levels**, so the player can keep switching quality. Also
  any station the app can't open or that stays silent this way. Pause shows
  `Paused` and play is live. A short interruption (Siri, a prompt) doesn't stop
  these on iOS: the player rides it out on its cache, as before this feature.
- **HLS position:** capture starts three segments from the end. A playlist that
  ends before the next segment by no more than its own number of segments comes
  from a server that lags behind: keep the place. Further behind, or still behind
  after three target durations without new audio, rejoin three segments from its
  end. Not behind but nothing new for that long is a drop. Empty playlists are
  ignored.

### Off switch

A toggle in Advanced settings, on by default. Off plays every station directly.
A change applies the next time a station starts.

- Title: `Save audio when paused`
- Description: `Keeps up to 2 minutes of live radio when you pause, so you can pick up where you left off. Turn this off if a station won't play.`

---

## 4. Entry points

| Surface | What it shows | What it does |
|---|---|---|
| **Now Playing** | Status line (§7). LIVE pill whenever delay > 0 or a buffer is held while paused. | Play/Pause behaves per §3. LIVE jumps to live. |
| **Mini player** | Short status line. LIVE pill (same rule). | Same as Now Playing. |
| **CarPlay** | LIVE button in `CPNowPlayingTemplate` (existing `forward.end.fill`). Subtitle shows delay. | Same. |
| **Android Auto** | LIVE custom action (add `SEEK_TO_LIVE` to the custom layout while delay > 0). Subtitle shows delay. | Same. |
| **Android notification** | Same LIVE custom action as Auto (Media3 custom layout drives both). | Same. |
| **iOS lock screen / Control Center** | Subtitle shows delay. **No LIVE button**: iOS offers no custom remote command button (see §8). | Play/Pause behaves per §3. |
| **Home-screen widget (Android)** | Status text (§7). | Play/Pause. |
| **Headset / Bluetooth / Siri / Assistant "pause"** | — | Same as user pause. |

## 5. States and transitions

```mermaid
stateDiagram-v2
    [*] --> Live
    Live --> PausedBuffering: user pause
    Live --> InterruptedBuffering: interruption begins (call / transient focus loss / iOS interruption)
    Live --> Live: duck (volume only)

    PausedBuffering --> PausedBuffering: buffer reaches 120 s (oldest audio drops)
    PausedBuffering --> Behind: user play (buffer ≥ min)
    PausedBuffering --> Live: user play (buffer < min) / LIVE tapped
    PausedBuffering --> Paused: idle limit hit (15 min) / capture fails with no usable audio

    InterruptedBuffering --> Behind: interruption ends, auto-resume allowed
    InterruptedBuffering --> PausedBuffering: interruption ends, no auto-resume (iOS shouldResume=false / Android permanent loss)
    InterruptedBuffering --> PausedBuffering: user taps pause during interruption

    Behind --> PausedBuffering: user pause (delay keeps growing, cap 120 s)
    Behind --> InterruptedBuffering: interruption begins
    Behind --> Live: LIVE tapped
    Behind --> LiveRejoin: live stream drops and reconnect needed (§6)
    LiveRejoin --> Live: reconnected

    Paused --> Live: user play

    Live --> [*]: stop / channel change / car disconnect
    Behind --> [*]: stop / channel change / car disconnect
    PausedBuffering --> [*]: stop / channel change / app killed
```

Notes:
- `Paused` is the plain paused state with no buffer (equivalent to today's iOS pause).
- A **channel change from any state** discards the buffer and plays the new
  channel live (§6).
- **Sleep-timer expiry** pauses radio **without** starting a buffer (see
  `sleep-timer.md`). It lands in `Paused`, not `PausedBuffering`.

## 6. Edge cases

| # | Case | Required behavior |
|---|---|---|
| E1 | **Buffer full at 120 s** while paused or interrupted | Capture continues as a rolling window. Status shows `2:00` and stops growing. No alert. |
| E2 | **Paused longer than 120 s** | Resume at 120 s behind live (oldest buffered point). Announce delay (§9). |
| E3 | **Idle limit (15 min paused)** | Stop capture, delete buffer, drop the LIVE pill. Status: `Paused`. Play joins live. |
| E4 | **Stream drops during capture** (network loss, server closes) | Keep what was captured. Retry capture once after 2 s. If it still fails, freeze the buffer. On resume, play the frozen buffer, then reconnect live and show the `Back to live` toast. Pausing again while it plays shows what is left of it. A buffer under the minimum (~2 s / 4 KB) is treated as no buffer: Play goes live. |
| E5 | **Live stream drops while Behind** (continuation capture dies) | Finish playing what is buffered, then reconnect at live with the `Back to live` toast. Never play silence while waiting. |
| E6 | **Network change** (Wi-Fi ↔ cellular) during capture | Same as E4. While live: reconnect at once, no toast. |
| E7 | **Switching channel while buffered or behind** | No confirmation. Discard buffer, play new channel live. Switching back to the old channel is live too, because the buffer is per-session, not per-channel. |
| E8 | **Switching to library/audiobook/podcast while buffered** | Discard the radio buffer. |
| E9 | **App backgrounded while paused** | Capture continues (the 15 min idle limit applies). If the OS suspends the app anyway, the buffer stops growing. On resume, behave as E4 (play what exists, then rejoin live). See §8 for platform mechanics. |
| E10 | **App killed / process death** | Buffer discarded. Temp files are deleted at next launch. After relaunch, play is live. |
| E11 | **Interruption ends, OS says don't auto-resume** (iOS `shouldResume=false`, Android permanent `AUDIOFOCUS_LOSS`) | Go to `PausedBuffering` (keep the buffer, no auto-play). The user's Play resumes from the buffer. This replaces Android's current stop-and-discard. |
| E12 | **User presses Pause during an interruption** | Interruption auto-resume is cancelled. Stay in `PausedBuffering`. |
| E13 | **Interruption that started > 30 s ago before capture could begin** (iOS rule today) | Removed. Capture starts at interruption begin on both platforms. |
| E14 | **CarPlay / Android Auto disconnect** while buffered or behind | Existing behavior is stop on disconnect, so discard the buffer. On reconnect, play is live. |
| E15 | **AirPlay** (iOS) | Unchanged. Audio is decoded locally and routed, so the buffer works. |
| E16 | **Chromecast** (Android) | The receiver pulls the stream URL itself, so there is **no local buffer while casting**. Pause or resume on a cast session goes live. LIVE pill hidden. Starting a cast while behind discards the buffer and casts live. Ending a cast resumes locally at live. |
| E17 | **Storage full** (less than 64 MB free) when pausing | No buffer. Pause behaves like plain `Paused`. Log it, no user alert. |
| E18 | **Rapid pause/play** (< 1 s) | Resume in place. A sub-minimum buffer is treated as live with zero delay, so no LIVE pill flashes. |
| E19 | **SXM / metadata** while behind | Track metadata shown is "now airing", not "now hearing". Acceptable for v1, see Q3. |
| E20 | **Call or Siri before the station has been heard** (waiting to connect, connecting, retrying) | Nothing starts during the call. Afterwards it plays live. |
| E21 | **Play or LIVE during a call**, when the system won't give the app the audio | Refused: nothing changes, the saved audio is kept, and playback still resumes after the call. |
| E22 | **Reconnecting live fails with an error, then the network returns** (E4/E5) | The retry still shows `Back to live`. The listener's own Play doesn't. |

## 7. UI copy

Times use `m:ss` (`0:45`, `2:00`). Copy is identical on both platforms.

Paused radio shows the saved time, not the listening time. The song stays as
the title. The status line takes the place of the artist line only, in the mini
player, in the car and on the lock screen or notification. Full Now Playing
shows both song and artist.

| Context | Status line (Now Playing / mini / car subtitle / lock screen) |
|---|---|
| Live, playing | *(unchanged, platform's existing live status)* |
| Paused, buffering | `Paused · 0:45 saved` |
| Paused, buffer full | `Paused · 2:00 saved` |
| Interrupted, buffering | `Interrupted · 0:20 saved` |
| Behind live, playing | `1:20 behind live` |
| Paused, no buffer (idle limit, casting, sleep timer) | `Paused` |
| Widget (Android) behind | `1:20 behind live` (replaces `Catching up...`) |

| Control | Visible label | Accessibility label | Accessibility hint |
|---|---|---|---|
| LIVE pill (Now Playing, mini player) | `LIVE` | `Jump to live` | `Skips ahead to the live broadcast` |
| LIVE car/notification action | (icon) | `Jump to live` | — |

Toasts / snackbars:
- Rejoined live after a stream drop (E4/E5): `Back to live` (auto-dismiss 3 s).

Retire: `Catching up · Ns behind` (iOS), `Catching up...` (Android), and the
a11y label `Skip to live`. "Catching up" implies the app will close the gap
automatically, and it never does.

## 8. Per-platform notes

Implementation can differ. The outcome in §3–§7 must not.

**iOS**
- iOS suspends apps that produce no audio. A user pause keeps the audio engine
  running, so capture goes on. During a long interruption iOS may suspend the
  app; then E9 applies.
- tvOS has no LIVE control and plays every station directly.
- **Lock screen has no LIVE button.** `MPRemoteCommandCenter` has no custom
  buttons. Accepted platform limitation: the delay still shows in the subtitle,
  and LIVE is one tap away in app, mini player, and CarPlay. Do **not** repurpose
  next-track (it means next channel today).
- VoiceOver announcements: `UIAccessibility.post(notification: .announcement, …)`.

**Android**
- Permanent `AUDIOFOCUS_LOSS`: keep the buffer and go to `PausedBuffering`
  instead of `stop()` (E11).
- Background: the paused service may drop foreground status. Capture must run
  under the media foreground service (or a short-lived foreground job) for up
  to the idle limit, otherwise E9 fallback.
- Add `SEEK_TO_LIVE` to `buildCustomButtons` while delay > 0, so it shows in the
  notification and Android Auto.
- TalkBack: `contentDescription = "Jump to live"`. Use a polite
  `liveRegion` on the status line. One-shot announcements go through
  `View.announceForAccessibility` (or the Compose semantics equivalent).

## 9. Accessibility

- LIVE pill: label `Jump to live`, button trait/role, minimum 44 pt / 48 dp hit
  area (keep the small visual pill and expand the touch target).
- Status line is readable (`1 minute 20 seconds behind live`, not `1:20`).
  Expose a spoken form for screen readers.
- **Announcements** (one-shot, not per-second):
  - On resume into Behind: `Playing 1 minute 20 seconds behind live`
  - On LIVE tapped: `Live`
  - On `Back to live` toast: `Back to live`
  - When an interruption ends and auto-resumes from buffer: same as resume.
- Don't announce buffer-growth ticks. The status line updates at most every 5 s
  for assistive tech, the lock screen and the car. Until the first 5 s are saved
  it reads `Paused` there, never zero.
- Colour isn't the only signal. The pill reads `LIVE` and the status line
  says `behind live`.

## 10. Acceptance criteria

Run each on iOS **and** Android.

- [ ] AC1: Pause live radio for 30 s, then play. Audio resumes at the pause point (verify with a station ID or spoken time). Status reads `0:30 behind live`. LIVE pill visible.
- [ ] AC2: Pause for 3 min, then play. Resumes 2:00 behind live. Status `2:00 behind live`.
- [ ] AC3: While paused, status counts up `Paused · 0:05 saved` … and stops at `Paused · 2:00 saved`.
- [ ] AC4: Behind live, let it play 5 min. Delay stays constant, with no jump forward and no silence.
- [ ] AC5: Behind live by 1:00, pause 30 s, play. Delay is 1:30. Pause 2 min more, play. Delay is 2:00 (cap).
- [ ] AC6: Tap LIVE (Now Playing, mini player, CarPlay/Auto, Android notification). Playback jumps to live, pill disappears, `Live` is announced.
- [ ] AC7: Incoming phone call for 20 s, then hang up. Radio auto-resumes at the cut-off point, `0:20 behind live`.
- [ ] AC8: Voice assistant / non-duckable app audio for 10 s. Same as AC7.
- [ ] AC9: Navigation prompt (duck). Volume dips, no buffer, no LIVE pill.
- [ ] AC10: Android: another media app takes permanent focus. Radio enters `Paused · … saved`. Pressing play resumes from the buffer. iOS: interruption ends with `shouldResume=false`. Same result.
- [ ] AC11: Pause 16 min, then play. Joins live, no LIVE pill (idle limit).
- [ ] AC12: Pause, enable airplane mode for 60 s, disable, play. Plays captured audio, then rejoins live with the `Back to live` toast.
- [ ] AC13: Behind live, switch channel. New channel plays live, no pill. Switch back: live.
- [ ] AC14: Behind live, start an audiobook. Radio buffer discarded (no temp files remain).
- [ ] AC15: Pause, background the app 2 min, foreground, play. Resumes from buffer (or per E9 fallback, never silence or an error).
- [ ] AC16: Pause, force-kill, relaunch, play. Plays live. Time-shift temp directory is empty.
- [ ] AC17: CarPlay/Auto: pause from the car, play. Resumes from buffer. LIVE control present on car screen while behind.
- [ ] AC18: Car disconnect while behind. Playback stops. Reconnect and play goes live.
- [ ] AC19: iOS AirPlay: AC1 passes on an AirPlay route.
- [ ] AC20: Android Chromecast: pause/resume goes live, no LIVE pill, no capture traffic.
- [ ] AC21: Sleep timer expiry on radio. `Paused`, no capture, play goes live.
- [ ] AC22: VoiceOver/TalkBack: pill reads `Jump to live, button`. Resume announces the delay. No per-second chatter.
- [ ] AC23: Library/audiobook/podcast pause/resume unchanged (regression).
- [ ] AC24: Copy matches §7 exactly. No `Catching up` strings remain.
- [ ] AC25: `Save audio when paused` off: pause shows `Paused`, play is live. On again: buffers from the next station start.
- [ ] AC26: HLS station with several quality levels: plays as before, pause shows `Paused`, play is live.

## 11. Open questions for PO

| # | Question | Proposed default |
|---|---|---|
| Q1 | Over 120 s paused: resume **120 s behind live** (rolling window, continuous afterwards) or **at the pause point**, playing 120 s then jumping to live? | **Rolling window.** Continuous audio after resume, and it matches DVR convention. The cost is losing the first part of a long pause. |
| Q2 | How long may a paused radio session keep capturing in the background (data/battery)? | **15 minutes**, then discard and resume live. |
| Q3 | While behind, should track metadata (SXM / now-playing title) reflect what's *heard* rather than what's *airing*? | **No for v1.** Show airing metadata. File a follow-up if users notice. |
| Q4 | iOS lock screen can't host a LIVE button. Is that platform difference acceptable? | **Accept.** Delay shows in the subtitle, and LIVE is available in app, mini player, and CarPlay. |
