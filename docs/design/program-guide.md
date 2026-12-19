# Program Guide Screen (iOS): Parity Spec

**Status:** Spec, ready for engineering
**Bead:** parity-t68.4 (gap:ios). Size: **S**. Straight copy, with two source bugs left out.
**PO decision (2026-12-18):** copy Android's behavior from a short spec and merge after review.
**Audience:** iOS engineers, QA

Code was read at iOS `origin/dev` e15577c and Android `origin/main` 17470dd.
Android paths are under `app/src/main/java/com/adagiostream/android/`, and iOS
paths are under `AdagioStream/`.

---

## 1. What Android does today

| | Behavior | Code |
|---|---|---|
| Entry | Calendar button beside the Live search field, label `Program guide` | `ui/screens/channels/ChannelsScreen.kt:109-111` |
| Exit | Back returns to Live. Tapping a channel tunes it, then returns to Live. | `ui/MainScreen.kt:216-221` |
| Layout | One vertical list, sectioned by group. It is not a time grid. No search, favorites section, collapse or pull-to-refresh. | `ui/screens/guide/GuideScreen.kt:92-118` |
| Contents | Visible, non-empty account groups, in Live's order | `ui/screens/guide/GuideViewModel.kt:47-68` |
| Row | Logo (or radio icon), channel name, current program, next programs | `GuideScreen.kt:121-190` |
| Current program | `start - end`, `LIVE` badge, title (2 lines), description (3 lines) | `ui/screens/epg/EPGView.kt:102-144` |
| Next programs | Up to 3 titles on one line | `GuideScreen.kt:179-188` |
| Clock | Re-evaluates every 30 s | `GuideViewModel.kt:88` |
| Lookup key | The channel's own account entry (`<accountId>:` + `epgChannelID`, else the channel ID), then the shared entry under the bare ID. As changed by Android PR #65 (`c9341a3`, approved, not yet merged); iOS follows on `fix/epg-account-key`. | `GuideViewModel.kt:63`; `model/Channel.kt:20-25` |

**The bead is out of date on one point.** It says Android also has a
per-channel guide sheet. That sheet exists but nothing opens it:
`showEPGChannel` (`ChannelsScreen.kt:83`) is never set. iOS does have a working
per-channel guide (context menu and swipe in `ChannelRowView.swift`). That is a
gap on Android and needs its own parity issue.

## 2. What iOS should do

**Entry.** Add a calendar toolbar button to Live, next to the existing
`Group options` menu (`Views/Channels/ChannelListView.swift:80-111`). Push the
guide onto Live's navigation stack. Keep the per-channel guide as it is.

**List.** Show one section per visible, non-empty group, in the same order as
Live (`ProviderManager.sortedVisibleGroups`). Section headers are not
collapsible. Reuse the time, badge and text styling from `Views/EPG/EPGView.swift`.

**Program rules.**
- Current: `start <= now < end`.
- Next: programs with `start > now`, sorted by start, first three.
- Update at least every 30 seconds while the screen is visible.

**Tap.** Tune the channel and return to Live. Pass the **displayed group's
channels** to the player, as Live already does (`ChannelListView.swift:206-207`),
so next and previous work.

**States**

| State | Show |
|---|---|
| Loading, no channels yet | Spinner |
| No visible channels | `No channels available` |
| Channel has no current program | `No program data`. Still show `Up next` if there is a next program. |
| Offline or guide download failed | The last guide data in memory, otherwise `No program data` on each row. No error banner, matching Android. |
| Guide data arrives while open | Rows update in place and the scroll position stays |

**Copy:** `Program Guide` (title), `Program guide` (button label),
`Up next: A, B, C`, `No program data`, `No channels available`, `LIVE`.

**VoiceOver.** Each row is one button. Example: "BBC Radio 4, now The Archers,
19:00 to 19:15, up next Front Row". Group names are headings. Hide the logo.

## 3. Edge cases

| Case | Behavior |
|---|---|
| Same channel in two groups | It appears in both. Tapping plays it within the group that was tapped. |
| Overlapping programs | Show the first match, as Android does |
| Gap between programs | `No program data` plus `Up next` |
| Group hidden while the guide is open | Its section disappears |
| Very long lists | Use a lazy list. Don't compute rows that aren't visible. |

## 4. Differences and source bugs not to copy

- Android finds the tapped channel's group by name (`GuideViewModel.kt:77-84`).
  Under By Provider or By Source grouping the names don't match
  (`service/account/AccountManager.kt:881-891`), so the player gets an empty
  channel list and next/previous do nothing. **Fix on Android; don't copy.**
- Android's guide collects load errors (`GuideViewModel.kt:43`) and never shows
  them. iOS Live already shows load errors, so nothing is lost.

## 5. Acceptance criteria

- [ ] AC1: Live has a `Program guide` button that opens the guide. Back returns to Live.
- [ ] AC2: Groups and channels match Live's visible groups and order.
- [ ] AC3: Rows show the current program and at most three next titles.
- [ ] AC4: A program that ends while the screen is open is replaced within 30 s.
- [ ] AC5: Tapping a row tunes the channel and returns to Live, and next/previous move through that group in **every** grouping mode.
- [ ] AC6: The no-channel, no-program and loading states use the copy above.
- [ ] AC7: VoiceOver reads each row as one button and group names as headings.
- [ ] AC8: A unit test covers current/next selection, including gaps and the exact start and end times.

## 6. Files and conflicts

New `Views/EPG/GuideView.swift`, and a toolbar item in `ChannelListView.swift`.
Put the current/next selection in a pure function so it can be tested.

No player, now-playing or Settings changes: it only calls the existing
`play(channel:)`. Safe alongside the time-shift and sleep-timer work.

## 7. Needs a PO decision

None for this feature. Two Android follow-ups should be filed: the empty
channel list bug (§4) and the unreachable per-channel guide (§1).
