# Short Guide on Tune for Xtream Channels (iOS): Parity Spec

**Status:** Spec, ready for engineering. One open question with a safe default.
**Bead:** parity-t68.5 (gap:ios). Size: **M**. Copy, except where Android's result looks like a bug.
**PO decision (2026-12-18):** copy Android's behavior from a short spec and merge after review.
**Audience:** iOS engineers, QA

Code was read at iOS `origin/dev` e15577c and Android `origin/main` 17470dd.
Android paths are under `app/src/main/java/com/adagiostream/android/`, and iOS
paths are under `AdagioStream/`. EPG rows below were re-read at Android PR #65
(`c9341a3`, approved, not yet merged), which changed how EPG entries are keyed.

---

## 1. What the apps do today

**Android**

| | Behavior | Code |
|---|---|---|
| Trigger | Each time the current channel changes to an Xtream channel | `ui/screens/nowplaying/NowPlayingViewModel.kt:206-219` |
| Request | `get_short_epg` with the stream ID and no `limit` | `service/parsing/XtreamCodesApi.kt:68-101` |
| Account | Only the enabled account that owns the channel. Never another account's credentials. Entries are stored per account (`<accountId>:<id>`). A channel reads its own account's entry first, then the shared entry under the bare id. The shared entry belongs to the first account in list order that has it. | `AccountManager.kt:619-642, 644-696`; `model/Channel.kt:20-25` |
| Decoding | Skips entries with no start, end or guide ID. Titles and descriptions are base64. | `XtreamCodesApi.kt:68-101, 150-163` |
| Result | A non-empty result **replaces** the whole list under the account's own key (still true at `c9341a3`). It also replaces the shared entry, but only if that entry has no owner or this account is the owner. Otherwise the shared entry is left alone. | `AccountManager.kt:625-637` |
| Failure | Silent. The existing data stays. | same |

**iOS** loads only the full XMLTV guide, in the background
(`Services/ProviderManager.swift:680-689`), into `epgData`, which is keyed by the bare
channel ID and merged with the newest load winning (`:657, :684`). If that fails for an Xtream account,
nothing is shown. A channel doesn't record which account it came from:
`Models/Channel.swift` has only `providerName`, and account names may repeat.

## 2. What iOS should do

1. When the current channel changes to one from an enabled Xtream account,
   request its short guide in the background. Playback never waits for it.
2. Use only the account that owns the channel, matched by **account ID**. Add an
   optional `providerID` to `Channel`. Old saved data must still decode.
3. Put the result in `ProviderManager.epgData` by the account-keyed rule Android
   has at `c9341a3`: store it under the account's own key, and under the bare ID
   only if no other account owns that entry (the owner is the first account in
   list order that has it). Readers check the account's own key, then the bare
   ID. iOS is being built to this rule on branch `fix/epg-account-key`; build on
   it, don't add a second key scheme. Live, the per-channel guide, Now Playing, the
   lock screen and CarPlay read from there and update on their own.
4. Cancel or ignore a request if the user has tuned elsewhere.
5. On failure or an empty result, keep the existing data and show nothing. Log
   it without the server address or credentials.

There are no new screens or copy. The user sees program titles for channels
that had none. Offline, the request fails silently.

## 3. Edge cases

| Case | Behavior |
|---|---|
| Account missing, disabled, or channel from an M3U | No request |
| Two accounts with the same name | The right one is used, because matching is by ID |
| Same channel tapped again | No new request. iOS skips the replay (`AudioPlayerService.swift:506`). |
| Fast channel surfing | Only the last channel's result is applied |
| Timestamps sent as text or as numbers | Accept both. *Assumption: real servers send text.* |
| Title isn't valid base64 | Show it as received |
| Full guide finishes loading later | It rebuilds the map, as on Android. The short guide is fetched again on the next tune. |
| Custom playlist entry | No request |

## 4. Differences

- **Trigger place.** Android's trigger sits in a screen's view model, so it
  probably doesn't run when only the car is in use (assumption). On iOS, observe
  the current channel from outside the player, so it works in CarPlay too.
- **Base64 (bug on Android).** Android accepts decoded text only if every
  character is on a short allowed list (`XtreamCodesApi.kt:150-163`). A title
  containing a quote mark, `%` or `+` fails the check, so raw base64 is shown.
  iOS should accept any valid base64 that decodes to valid UTF-8 text. **File
  the Android bug.**

## 5. Acceptance criteria

- [ ] AC1: Tuning an Xtream channel with no guide data shows its current program in Now Playing without reopening anything.
- [ ] AC2: Exactly one request per channel change, to the owning account only.
- [ ] AC3: No request for M3U channels, custom entries, or disabled or deleted accounts.
- [ ] AC4: A failed, empty or slow response doesn't change existing data or delay audio.
- [ ] AC5: A late response for a previous channel isn't applied to the new one.
- [ ] AC6: Titles with accents, quotes and symbols display correctly.
- [ ] AC7: Channels saved by an earlier version still load.
- [ ] AC8: Unit tests cover decoding (text and number times, bad base64, missing fields) and account matching. Mirror Android's `AccountManagerXtreamShortEpgTest.kt`.

## 6. Files and conflicts

`Services/XtreamCodesAPI.swift` (request), `Models/Channel.swift`
(`providerID`), `Services/ProviderManager.swift` (set the ID at `:487-501`,
including the branch that rebuilds channels when cleaning names; fetch and
store), plus a small observer of the current channel.

**Touches the now-playing state indirectly:** new titles reach the lock screen
through `AudioPlayerService+NowPlayingInfo.swift:142-147`, which the time-shift
branch also edits. Don't edit that file here. Build after the Guide (t68.4),
which shows the same data.

## 7. Needs a PO decision

| # | Question | Recommendation |
|---|---|---|
| Q1 (parity-t68.21) | Android still throws away the rest of the day's schedule for the account's own key and keeps only the few programs in the short guide, until the next full load. Copy that? | **No.** Merge the short guide into the channel's schedule. Fix Android to match. |

**Working default until Q1 is answered: merge.** Programmes the short guide
covers are updated, and the rest are kept. Match a short-guide programme to an
existing one by overlap: if they overlap, the short guide's entry wins and the
old one is dropped. A programme whose start time changed counts as an overlap,
so the new times win. Sort by start time. Apply this to the account's own key,
and to the bare-ID entry only when that account owns it. Keep the combine step
in one function, so answering "replace" is a small change. Everything else can
be built without this answer.
