# TalkBack Audit (Android): Labels to Fix

**Status:** Audit, ready for engineering
**Bead:** parity-t68.15 (gap:android). Size: **M**, or three small changes (§7)
**PO decision (2026-12-18):** match iOS from a short spec and merge after review.
**Audience:** Android engineers, QA

Covers every screen in Android `origin/main` 17470dd. Paths are under
`app/src/main/java/com/adagiostream/android/`. The iOS wording is from
`origin/dev` e15577c.

**Method.** This comes from reading the code, not from running TalkBack. Exact
speech, such as "double tap to activate", can vary by Android version. Confirm
each fix on a device.

**How to read the tables.** `{name}` is the item's own name. The iOS column says
**Yes** where the label is iOS's exact wording, **Adapted** where it follows iOS
with a change, and **—** where iOS has no equivalent. State belongs in
`stateDescription` or the control's role, not in the label.

---

## 1. Summary

| Priority | What | Where |
|---|---|---|
| **1. Silent or no name** | Switches, sliders, dropdowns, downloads in progress, saving buttons, unplayed dot, runners on base | §2 |
| **2. Wrong or unclear** | `Play/Pause`, `Edit`, `Delete`, `LIVE`, expanded state, hidden progress text, spoken stream addresses, controls that do nothing | §3, §4 |
| **3. Noise and structure** | Names read twice, no headings anywhere | §5, §6 |

No screen marks any text as a heading, so TalkBack users can't jump between
sections. `ui/screens/settings/SxmChannelGroupsScreen.kt:304-335` is a good
example to copy for rows with a name, count and state.

## 2. Silent, or read without a name

| Where | Now | Use | iOS |
|---|---|---|---|
| `ui/screens/accounts/AccountsScreen.kt:173` account switch | "On, switch" | `Enable {account}` | Adapted |
| `ui/screens/groups/GroupManagementScreen.kt:190` group switch | "On, switch" | `Enable {group}` | Yes |
| `ui/screens/setup/SetupScreen.kt:559` group switch | "On, switch" | `Enable {group}` | Yes |
| `ui/screens/accounts/AddAccountScreen.kt:272` switch | "Off, switch" | Make the whole row the switch: `Clean up channel names` | — |
| `ui/screens/settings/SettingsScreen.kt:568` switch | No name | Whole row: `Prefer Live Scores` | Adapted |
| `SettingsScreen.kt:636` switch | No name | Whole row: `Delete Episode After Played` | Adapted |
| `SettingsScreen.kt:748` switch | No name | Whole row: `Offline Mode` | Yes |
| `SettingsScreen.kt:1087` switch | No name | Whole row: `Enable Logging` | — |
| `SettingsScreen.kt:482` buffer slider | A percentage | `Buffer Duration`, state `{n} seconds` | — |
| `SettingsScreen.kt:294` dropdown | Only its value | `Text Size` | — |
| `SettingsScreen.kt:1200` dropdown | Only its value | `Startup Stream` | — |
| `SettingsScreen.kt:1263` text field | No name once filled | `New prefix` | — |
| `ui/screens/nowplaying/NowPlayingSheet.kt:639` seek bar, music | A percentage | `Seek`, state `{elapsed} of {total}` in words | Adapted |
| Same seek bar, books (`AudiobookNowPlayingSheet.kt:240`) | A percentage | `Seek within chapter`, or `Seek audiobook` with no chapters | Yes |
| `ui/screens/music/TrackDownloadButton.kt:41` queued or downloading | Button with no name | `Queued — tap to cancel download of {title}` or `Downloading {title} — tap to cancel` | Yes |
| `AddAccountScreen.kt:321` Save while saving | Button with no name | `Saving` | — |
| `SetupScreen.kt:472` Add Account while saving | Button with no name | `Adding account` | — |
| `ui/screens/podcasts/PodcastEpisodeRow.kt:59` unplayed dot | Nothing | Row state `Unplayed` | — (iOS is silent too) |
| `ui/components/BaseballDiamond.kt:39`, used at `ChannelListItem.kt:104` and `NowPlayingSheet.kt:202` | Nothing | `Runners on first and third`, `Bases loaded`, or `Bases empty` | — |
| `ui/screens/audiobooks/AudiobookDetailScreen.kt:91` spinner | No name | `Loading audiobook` | — |
| `ui/screens/channels/ChannelsScreen.kt:94`, `GroupManagementScreen.kt:70`, `ui/screens/music/SearchResultsScreen.kt:87` search fields | No name once filled | `Search channels`, `Search groups`, `Search music library` | First and last: Yes |

## 3. Wrong, or missing which item it means

| Where | Now | Use | iOS |
|---|---|---|---|
| `ui/components/MiniPlayerBar.kt:205`, `NowPlayingSheet.kt:313, 505` | `Play/Pause` always | `Pause` while playing, else `Play` | Yes |
| `MiniPlayerBar.kt:195`, `NowPlayingSheet.kt:350` | `LIVE` | `Jump to live`. **Already fixed on the time-shift branch; don't do it here.** | Yes |
| `NowPlayingSheet.kt:299, 321` radio | `Previous`, `Next` | `Previous channel`, `Next channel` | Yes |
| `NowPlayingSheet.kt:491, 513` music | `Previous`, `Next` | `Previous track`, `Next track` | Yes |
| `NowPlayingSheet.kt:270` | `Love track`, `Unlove track` | `Love` or `Remove from Loved`, state `Loved` or `Not loved` | Yes |
| `NowPlayingSheet.kt:329`, `ChannelListItem.kt:125` | `Add to favorites` | `Add {channel} to favorites` or `Remove {channel} from favorites`, state `Favorited` or `Not favorited` | Yes |
| `GroupManagementScreen.kt:213, 219` | `Add to favorites` | `Add {group} to favorites` or `Remove {group} from favorites` | Yes |
| `ui/components/GroupHeader.kt:56`, `ChannelsScreen.kt:318` | "Sports, 12, Expand" | `{group}, {n} channels`, state `Expanded` or `Collapsed`. Hide the chevron. | Adapted |
| `ui/screens/licenses/LicensesScreen.kt:163` | "Expand" in the row | State `Expanded` or `Collapsed`. Hide the chevron. | Adapted |
| `AddAccountScreen.kt:402, 540` | `Test Connection` even while testing | Remove the override so `Testing…` is read | — |
| `AddAccountScreen.kt:467` | `Check Server` even while checking | Remove the override so `Checking…` is read | — |
| `AddAccountScreen.kt:565` | `Sign in with SSO` hides the server's own button text and `Signing in…` | Remove the override | — |
| `AccountsScreen.kt:204` | `Edit` | `Edit {account}` | — |
| `ui/screens/m3us/MyM3UsScreen.kt:235, 240` | `Edit account`, `Delete account` | `Edit {account}`, `Delete {account}` | — |
| `MyM3UsScreen.kt:292` | `Options` | `Options for {playlist}` | Adapted |
| `ui/screens/m3us/PlaylistDetailScreen.kt:212, 216` | `Add stream`, `Options` | `Add stream to {group}`, `Options for {group}` | — |
| `PlaylistDetailScreen.kt:287` | `Remove` | `Remove {stream}` | Adapted |
| `PlaylistDetailScreen.kt:278` stream row | **Reads the full stream address aloud**, which can contain a username and password | Row label `{stream}` only | Yes |
| `ui/screens/loved/LovedTracksScreen.kt:251` | `Remove` | `Remove {title} from Loved` | Adapted |
| `SettingsScreen.kt:1254, 1279` | `Remove`, `Add` | `Remove prefix {prefix}`, `Add prefix` | — |
| `TrackDownloadButton.kt:36` | `Download` | `Download {title}` | Yes |
| `TrackDownloadButton.kt:48` | `Downloaded — tap to delete` | `Downloaded — tap to delete {title}` | Yes |
| `TrackDownloadButton.kt:55` | `Download failed — tap to retry` | `Download failed — tap to retry {title}` | Yes |
| `AudiobookDetailScreen.kt:262` | `Cancel download` | `Cancel download of {title}` | Yes |
| `ui/screens/music/StorageManagementScreen.kt:196` | `Delete download` | `Delete {title}` | Yes |
| `ui/screens/music/AlbumDetailScreen.kt:361`, `GenreDetailScreen.kt:241`, `SearchResultsScreen.kt:371` | `Add to playlist` | `Add {title} to a playlist` | Yes |
| `ui/screens/music/NavidromePlaylistDetailScreen.kt:373`, `NavidromePlaylistListScreen.kt:291` | `More options` | `More options for {name}` | Yes |
| `NavidromePlaylistDetailScreen.kt:120, 127` | `Play all`, `Download all` | `Play playlist from beginning`, `Download all tracks in this playlist` | Yes |
| `AlbumDetailScreen.kt:293` | "Download All (3/12)" | `Download all tracks in this album`, state `3 of 12 complete`. When done, `All tracks downloaded`. | Yes |
| `AlbumDetailScreen.kt:335`, `GenreDetailScreen.kt:218` | Reads the "▶" symbol, then a number | `played {n} times`, or `played 1 time` | Yes |
| `AlbumDetailScreen.kt:317` | A bare number, or a dash | `Track {n}`. Hide the dash. | Yes |
| `ui/screens/nowplaying/UpNextSheet.kt:148` | Plays on tap with no hint | `{title}, now playing` or `{title}, track {n}` | Yes |
| `ui/screens/m3us/AddToPlaylistSheet.kt:105`, `ShareReceiverActivity.kt` back button | The "<" symbol, then "Back" | `Back to playlists` | — |
| `SettingsScreen.kt:542, 687` intervals | "5 s", "5" | `5 seconds` | — |
| `res/layout/widget_now_playing.xml:53` | `Play/Pause` | `Play` or `Pause`, set from code | Yes |
| `widget_now_playing.xml:14` | `Channel artwork`, but it is the app icon | `Open Adagio Stream` | — |

`StarButton.kt:30-42` reads "{name}, Starred". iOS says `Star {name}`. Android's
version is clear and was chosen on purpose, so leave it.

## 4. Controls that do nothing for TalkBack

| Where | Problem | Fix |
|---|---|---|
| Drag handles: `ui/screens/favorites/FavoritesScreen.kt:104`, `GroupManagementScreen.kt:132`, `LovedTracksScreen.kt:106`, `UpNextSheet.kt:120` | Read as a `Reorder` button, but double-tap does nothing. **There is no way to reorder.** | Add `Move Up` and `Move Down` row actions, then hide the handle. The words are already used in `MyM3UsScreen.kt:302, 309`. |
| `LovedTracksScreen.kt:143` loved song row | Reads as tappable, but a tap does nothing. The search links are only on an unnamed long press. | Remove the empty tap. Name the long press `More options for {title}`. iOS: Yes. |
| `ChannelListItem.kt:51` long press | No name | `Add to playlist` |
| `ChannelsScreen.kt:344` group long press | No name | `Group options` (iOS wording) |
| `MiniPlayerBar.kt:87` | Tap has no purpose named | Action name `Open Now Playing` |

## 5. Read twice, or not useful

Set `contentDescription = null`, because the text beside it says the same thing:
- **Logos and covers:** `ChannelListItem.kt:69`, `ui/screens/guide/GuideScreen.kt:144`,
  `MiniPlayerBar.kt:108, 229`, `NowPlayingSheet.kt:133, 237, 403`,
  `AudiobookNowPlayingSheet.kt:101`, `LovedTracksScreen.kt:208`, `PlaylistDetailScreen.kt:253`
- **Arrows in Settings cards** ("Go to …"): `SettingsScreen.kt:176, 204, 723, 849, 877, 982`
- **Back icon beside the word Back:** `SetupScreen.kt:222, 356`
- **Result icons beside their message:** `AddAccountScreen.kt:487, 605`

Keep the description at `AddAccountScreen.kt:623` (`Connection failed`), since
the message beside it may not say that it failed. Keep the `Warning` icon at
`:678` for the same reason.

Read label and value together in `StatRow` (`SettingsScreen.kt:1167`), for
example "Favorites, 12".

## 6. Headings and announcements

**Headings.** Add heading semantics to:
- `SettingsScreen.kt:1005` (shared section title) and the setting titles below it
- `ChannelsScreen.kt:302`, `GroupHeader.kt:42`, and the group names in `GuideScreen.kt`
- `GroupManagementScreen.kt:118, 155`, `MyM3UsScreen.kt:187`, `PlaylistDetailScreen.kt:200`
- `SearchResultsScreen.kt:259`, `StorageManagementScreen.kt:115`, `SxmChannelGroupsScreen.kt:248, 258`
- `Continue Listening`: `AudiobookListScreen.kt:132`, `PodcastLibraryScreen.kt:174`
- Screen and sheet titles set as plain text: `FavoritesScreen.kt:67`, `LovedTracksScreen.kt:68`,
  `MusicLibraryScreen.kt:95`, `AccountsScreen.kt:93`, `UpNextSheet.kt:99`, `AudiobookChapterListSheet.kt:58`

**Announcements.** Make these polite live regions, so a result is spoken when it
appears: `AddAccountScreen.kt:299` and `:598`, `SetupScreen.kt:454`,
`ChannelsScreen.kt:142`. Never do this for playback time or the sleep timer.

## 7. Acceptance criteria, order and conflicts

- [ ] AC1: Every control in §2 has a name, and switches say what they switch.
- [ ] AC2: Every label in §3 matches the table, with the item's real name.
- [ ] AC3: Play buttons change between `Play` and `Pause` with the player.
- [ ] AC4: With TalkBack on, a user can reorder favorites, groups, loved songs and Up Next.
- [ ] AC5: No stream address is ever read aloud from a custom playlist row.
- [ ] AC6: No row reads its own name twice.
- [ ] AC7: Heading navigation moves through Settings, Live, Search and the guide.
- [ ] AC8: Compose tests check the names and states for switches, download buttons and play buttons.
- [ ] AC9: One manual TalkBack pass through every screen before closing the bead.

| Change | Files | When |
|---|---|---|
| A. Lists, accounts, music, podcasts, setup | Everything not named below | Now. No conflict. |
| B. Player | `MiniPlayerBar.kt`, `NowPlayingSheet.kt`, `AudiobookNowPlayingSheet.kt`, `UpNextSheet.kt`, widget | After time-shift and the sleep timer merge |
| C. Settings | `SettingsScreen.kt` | Before or after the car resume setting (t68.14), not at the same time |

Line numbers will move when those branches merge. Search for the quoted text.

**No visible text changes**, except that hiding or merging is for TalkBack only.

## 8. Not checked

- The Cast button (`ui/components/CastButton.kt`) uses Google's own control,
  which should name itself (assumption).
- Contrast, text scaling and touch target size were not audited.
- Android Auto screens are drawn by the car, not by this app.

## 9. Needs a PO decision

None. Two things to know: the reorder actions in §4 are new for Android, but iOS
list reordering already gets them from the system (assumption). And iOS is also
silent about unplayed episodes, which needs its own small iOS issue.
