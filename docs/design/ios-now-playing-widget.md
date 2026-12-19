# Now Playing Widget (iOS): Parity Spec

**Status:** Built (beads_mobilemusic-f3rd). Merging needs the PO to finish §9 first.
**Bead:** parity-t68.16 (gap:ios). Size: **M**. Copy of Android, except the artwork, where the PO asked for more than Android does.
**PO decision (2026-12-18):** iOS adds a now-playing widget matching Android: channel name, status, artwork and play/pause. Tapping it opens the app.
**Audience:** iOS engineers, QA, and the PO for §6

Code was read at iOS `origin/dev` e15577c and Android `origin/main` 17470dd.
Android paths are under `app/src/main/`, and iOS paths are under `AdagioStream/`.

---

## 1. What Android does today

| | Behavior | Code |
|---|---|---|
| Size | One wide, short widget (250 x 60 dp minimum, resizable) | `res/xml/now_playing_widget_info.xml` |
| Name | Channel name, one line. `Not Playing` when there is none. | `widget/NowPlayingWidgetProvider.kt` |
| Status | `Playing`, `Paused`, `Buffering...`, `Catching up...`, the error text, or blank | `service/player/AudioPlaybackService.kt:357-383` |
| Artwork | **Always the app icon.** The update has no artwork at all. | `NowPlayingWidgetProvider.kt`, `updateWidget` |
| Button | Play/pause. Works even if the app was closed. | same, `buildToggleIntent` |
| Tap | Artwork or name opens the app. The status line does nothing. | same |
| State kept | The last values are saved, so a stopped app can leave old text showing | same |

**Bug:** only the channel name is sent. While music or a book plays, Android
shows `Not Playing` beside `Playing`.

The time-shift branch changes the status text while radio is paused or behind
live. iOS should use its own matching text from that work.

## 2. What iOS should do

One **medium** home-screen widget named `Now Playing`, with the description
`Shows currently playing channel and playback controls` (Android's text).

| State | Name | Status | Button |
|---|---|---|---|
| Never played, or stopped | `Not Playing` | blank | Play: resumes the last item if the app can, otherwise does nothing |
| Playing | Channel name | `Playing` | Pause |
| Paused | Channel name | `Paused`, or the time-shift status | Play |
| Buffering | Channel name | `Buffering...` | Play, as on Android |
| Error, including offline | Channel name | The app's error text, one line | Play (retry) |

- **Music, books, episodes:** show the track, chapter or episode title in place
  of the channel name. This is what the mini player shows. Don't copy Android's bug.
- **Artwork:** the channel logo or cover, with the app icon as fallback (Q1).
- **Tap:** anywhere except the button opens the app.
- The widget has no loading screen. Its gallery preview uses sample data.

**VoiceOver:** "Now Playing, BBC Radio 4, Playing" as one element that opens the
app. The button reads `Play` or `Pause`. Hide the artwork.

## 3. How it works

1. The app writes a small snapshot to the App Group: title, status, playing or
   not, and a small image. It never writes stream addresses or account details.
2. It then asks WidgetKit to reload, only when one of those values changes. No
   per-second updates, so leave out timers and "seconds behind live" counts.
3. The button uses an `AudioPlaybackIntent` (iOS 17 and later, which is the
   app's minimum). Apple states that the system runs it
   [in the app's process](https://developer.apple.com/documentation/widgetkit/adding-interactivity-to-widgets-and-live-activities),
   so it can control the existing player.

## 4. Edge cases

| Case | Behavior |
|---|---|
| iPhone locked | Apple doesn't run widget buttons until the user unlocks |
| App was force-quit while playing | The widget may show `Playing` until the app next runs. On launch, write the true state first. |
| Delete All Data | Clear the snapshot and image, then reload (`Services/DataDeletionService.swift`) |
| Artwork still loading or failed | App icon, then one update when it arrives |
| Very long title | One line, cut at the end |
| Widget shown in CarPlay or on a Mac | The same content. Check it once; no special layout. |
| Sleep timer running | Not shown, as already decided in `sleep-timer.md` |

## 5. Acceptance criteria

- [ ] AC1: The widget appears in the gallery in medium size.
- [ ] AC2: Name, status, artwork and button follow the app for radio, music, books and episodes.
- [ ] AC3: Play and pause work with the app in front, in the background and closed, without opening it when there is something to resume.
- [ ] AC4: Tapping elsewhere opens the app.
- [ ] AC5: Delete All Data returns it to `Not Playing` with the app icon.
- [ ] AC6: The snapshot holds no stream addresses, usernames or tokens.
- [ ] AC7: VoiceOver reads the widget and button as above. Text scales and stays readable in light, dark and tinted modes.
- [ ] AC8: A unit test maps player state to the snapshot for every row in §2.

## 6. What needs the PO's Apple Developer account

Team, App Group and bundle IDs come from `project.yml`.

| Item | Status |
|---|---|
| App Group `group.com.adagiostream.app` | **Already exists.** The app and the share extension use it. |
| Bundle ID for the widget, proposed `com.adagiostream.app.widget` | **New.** Must be registered. |
| App Group switched on for that bundle ID | **New.** Must be done for each bundle ID. |
| Provisioning profile for the widget | **New.** |

**The share extension covers only the App Group itself.** Its bundle ID and
profile can't be used for the widget.

*Assumption:* signing is automatic, because `project.yml` sets a team and no
manual profile. If so, Xcode signed in to the account, or Xcode Cloud, may
create all three new items. If not, the PO adds them in the developer portal.
Simulator builds and tests don't need any of this.

## 7. Files and conflicts

A new widget target in `project.yml`, a new folder for it, a shared snapshot
type (shared the way `Constants.swift` is with the share extension), a small
writer in the app, and `DataDeletionService.swift`.

**Touches the now-playing state.** Both branches in progress change when and
what the app publishes (`AudioPlayerService+NowPlayingInfo.swift`). Start after
they merge, and observe the player from a separate type instead of editing it.

## 8. Needs a PO decision

| # | Question | Recommendation |
|---|---|---|
| Q1 (parity-t68.26) | You asked for artwork, but Android shows only the app icon. Show the real logo or cover on iOS? | **Yes**, and file a gap for Android to do the same. |
| Q2 (parity-t68.26) | Offer other sizes, such as small or lock screen? | **Not now.** Android has one layout, and medium is the closest match. |

Everything can be built without these answers. Artwork can start as the app icon.

## 9. Before merging: steps for the PO

From the first merge on, every archive contains the widget, so a missing item
below makes the Xcode Cloud archive fail. Do this before merging the PR. The
account needs the Account Holder or Admin role.

1. **App Group.** [Identifiers](https://developer.apple.com/account/resources/identifiers/list),
   choose **App Groups** at the top right and check that
   `group.com.adagiostream.app` is there. It should be: don't create a second one.
2. **Bundle ID.** On the same page choose **App IDs**, then **+** > **App IDs** >
   **App**. Description `Adagio Stream Widget`, **Explicit** bundle ID
   `com.adagiostream.app.widget`, team `EWT2X7Q9ZJ`. Tick **App Groups** and
   nothing else. Continue, Register.
3. **App Group for that ID.** Open the new ID, **Configure** beside App Groups,
   tick `group.com.adagiostream.app`, Continue, Save.
4. **Profile.** Nothing to create by hand. `project.yml` sets a team and no
   profile or signing style, so signing is automatic, as for the share
   extension. Xcode makes the development profile and Xcode Cloud the App Store
   one. Only if you use manual profiles: create an **App Store Connect** profile
   for `com.adagiostream.app.widget`.
5. **Check on a Mac.** Check out the PR branch, run `./scripts/fetch-vlckit.sh`
   and `xcodegen generate`, and open the project. Select the target
   **NowPlayingWidget** > **Signing & Capabilities**: team set, **Automatically
   manage signing** on, App Group ticked, no red error. Run the app on an iPhone
   and go through the device checks below.
6. **Xcode Cloud.** Nothing to change. The scheme `AdagioStream` includes the
   widget because the app embeds it, and `ci_scripts/ci_post_clone.sh`
   regenerates the project. The workflow itself is only visible in App Store
   Connect: check that its Archive action uses the scheme `AdagioStream`. After merging, check
   that the first archive signs and that App Store Connect processes the build.
7. **App Store Connect.** No new app record. The widget ships inside the app.

The GitHub workflows (`tests.yml`, `lint.yml`, `codeql.yml`) build for the
simulator with `CODE_SIGNING_ALLOWED=NO` and need no change.

### Device checks

- Add the widget from the gallery. Look at it in light, dark and tinted, and with
  the largest text.
- Play radio, a song, a book and an episode. Pause and play each from the widget.
- Force-quit the app, then press Play: the last item starts and the app doesn't open.
- Press Pause on a widget left on `Playing` by a force-quit: nothing starts.
- Lock the phone while playing, then unlock: the widget is right.
- VoiceOver, and Delete All My Data.

## 10. Settled while building

- **Time-shift status.** Paused radio says `Paused`, without the saved time, and
  radio behind live says `Playing`. A running time would be wrong most of the time.
- **The button does what it says.** It isn't a toggle: a Pause left over from a
  force-quit starts nothing, and Play while buffering keeps buffering. On
  Android both toggle.
- **App closed.** Play uses the last-played item that CarPlay uses too. Not found
  (no account, deleted, offline without a download) does nothing. A song starts
  alone, from the beginning, because the queue isn't stored.
- **Artwork** is the station's logo, not the cover of a song on the radio.
  The snapshot is one file that holds the picture itself and no image address.
- **Accessibility text sizes** leave out the artwork, so that more of the name fits.
- **Names that are addresses.** A shared stream without a name is named after its
  address. The widget then shows `Adagio Stream`.
- **VoiceOver** says only `Not Playing` when nothing is loaded.
- **Delete All My Data** now stops playback, as on Android. Otherwise the next
  change would fill the widget again.
