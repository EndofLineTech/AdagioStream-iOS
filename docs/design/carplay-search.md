# Channel Search in CarPlay: Parity Spec

**Status:** Spec. Reaches **iOS 27 and later only** because of an Apple limit.
**Bead:** parity-t68.13 (gap:ios). Size: **S to M**. Copy of the behavior; the availability limit is Apple's.
**PO decision (2026-12-18):** copy Android's behavior from a short spec and merge after review.
**Audience:** iOS engineers, QA

Code was read at iOS `origin/dev` e15577c and Android `origin/main` 17470dd.
iOS paths are under `AdagioStream/`.

---

## 1. What Android Auto does today

`app/src/main/java/com/adagiostream/android/service/player/AudioPlaybackService.kt:1166-1210`:
- Matches any part of the channel name, ignoring case.
- Searches all channels from enabled accounts, **including hidden groups**, plus
  custom playlist entries. It doesn't search music, audiobooks or podcasts.
- Results are playable channels. Choosing one tunes it.
- Voice requests such as "play X" don't work on either app (tracked separately).

CarPlay has no search. Its root is one list titled `Adagio Stream`
(`CarPlay/CarPlayTemplateManager.swift:1085-1091`).

## 2. What Apple allows

The app has one CarPlay entitlement, `com.apple.developer.carplay-audio`
(`AdagioStream.entitlements`). No new entitlement is needed.

| Fact | Source |
|---|---|
| Audio apps may use the search template **from iOS 27** | [CarPlay Developer Guide](https://developer.apple.com/carplay/documentation/CarPlay-App-Programming-Guide.pdf), October 2026, p. 15 table and its footnote |
| Using a template the app type doesn't support raises an exception at runtime | Same guide, p. 15 |
| Audio apps may stack at most 5 templates | Same guide, p. 15 |
| Many cars hide the keyboard while driving. Search must be an extra route, never the main one. | Same guide, p. 25 |
| iOS disables the keyboard itself when the car requires it | Same guide, p. 51 |
| `CPSearchTemplate` is listed among the audio templates | [CarPlay audio](https://developer.apple.com/documentation/carplay/audio), [CPSearchTemplate](https://developer.apple.com/documentation/carplay/cpsearchtemplate) |

`CPSearchTemplate` itself has existed since iOS 12, so **the compiler won't warn**
if the iOS 27 check is missing. On iOS 17 to 26 the app could crash in the car.

**Unverified:** whether the app must also be built with the iOS 27 SDK, and how
this behaves in a real car.

## 3. What iOS should do

- On iOS 27 or later, add a magnifying-glass button to the root list's
  navigation bar. Before iOS 27, show nothing.
- Tapping it opens the system search screen. Results update as the user types.
- Match names over visible channels and custom playlist entries. This is the
  recommended default, pending an answer to Q2 (parity-t68.23). Android also
  searches hidden groups today.
- Each result shows the channel name, its current subtitle and its logo, like
  the existing channel rows. Only the first 12 results show a logo. A logo that
  takes longer than 0.3 s to load appears after the next keystroke.
- Choosing a result tunes it and opens Now Playing, through the existing
  `playChannelAndShowNowPlaying` (`:1138`). Next and previous move through the
  **channel's own group**, not the results.
- This puts three templates on the stack: root, search, Now Playing.

| State | Show |
|---|---|
| Empty text | No results |
| No match | An empty result list. Android also returns no results and adds no text of its own. |
| Channels still loading or no accounts | An empty result list. Results appear on the next keystroke after loading. |
| Offline | Search still works on loaded channels. Playing one fails as it does today. |
| Keyboard blocked while driving | The system handles it. No message from the app. |

Button label for VoiceOver: `Search channels`.

## 4. Edge cases

| Case | Behavior |
|---|---|
| Car limits list length | Cut to the length the system reports |
| Thousands of channels | Filter off the main thread and drop out-of-date results |
| Only spaces typed | Treat as empty |
| Car disconnects during search | Nothing is kept. The next connection starts at the root. |
| Same channel in an account and a custom playlist | Both are listed |

## 5. Acceptance criteria

- [ ] AC1: On iOS 27 or later in the CarPlay Simulator, the button opens search.
- [ ] AC2: On iOS 17 to 26, there is no button, and no path creates the search template.
- [ ] AC3: Typing part of a name in any case lists matching channels.
- [ ] AC4: Choosing a result plays it and opens Now Playing. Next moves within its group.
- [ ] AC5: No match shows an empty list, with no error.
- [ ] AC6: Results never exceed the car's list limit.
- [ ] AC7: A unit test covers the filter: case, hidden groups, custom entries, empty text.
- [ ] AC8: Checked once in a real car before release.

## 6. Files and conflicts

`CarPlay/CarPlayTemplateManager.swift` and one pure filter function. The
time-shift branch changes about six lines of the same file (the live button), so
expect at most a small merge. It doesn't change the player, the now-playing
state or Settings.

## 7. Needs a PO decision

| # | Question | Recommendation |
|---|---|---|
| Q1 (parity-t68.23) | Only iOS 27 users would get this. Build it now? | **Yes**, behind the version check. Don't build a substitute for older versions, since Apple doesn't allow one with this template. |
| Q2 (parity-t68.23) | Android's car search also finds channels in groups the user has hidden. Copy that? | **No.** Search visible channels only, like the phone search on both apps. Change Android to match. |

The filter is one line either way, so building can start before Q2 is answered.
