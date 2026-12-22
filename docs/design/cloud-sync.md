# Cloud Sync: Parity Spec

**Status:** Draft for PO approval. The PO answered the open questions on 2026-12-21 (§1). No build work before approval.
**Bead:** parity-cg0
**PO decisions (2026-12-19, final):** iCloud between Apple devices, Google Drive between Android devices, nothing between the two. No passwords or tokens in the file for Xtream, Subsonic and Audiobookshelf. M3U account addresses may sync as they are. The iCloud Keychain sync stays.
**Audience:** PO, iOS and Android engineers, QA. Platform-neutral unless a section names a platform.

Code read at iOS `origin/dev` bb99852, `fix/ios-batch-6` b4b3b15, `fix/channel-ids` eec9482, Android `origin/main` 1a49c49. Nothing was built or run. **[unconfirmed]** marks what no official page confirmed; §15 lists it all.

---

## 1. PO decisions (2026-12-21)

| # | Question | Decision |
|---|---|---|
| 1 | On or off after the update? | **Off, offered once** on both platforms |
| 2 | What does Delete All My Data reach? | **This device and the cloud copy.** Other devices keep their data and stop syncing. |
| 3 | Stations typed in or shared into a playlist, whose address may contain a login | **Sync them as they are**, like M3U addresses |
| 4 | Apple TV can't get passwords from other devices (§2) | **A full add-account screen on Apple TV**, so it can add accounts without another device. Accounts that arrive through sync ask for their password there. |
| 5 | Settings that start sound by themselves (startup channel, On Reconnect in the car) | **Per device**, not synced |
| 6 | "Last Played" in the car | **This phone only.** Last played doesn't sync at all. |

## 2. What we found

| Finding | Why it matters |
|---|---|
| **App data in iCloud Keychain never reaches Apple TV.** [Apple](https://developer.apple.com/documentation/security/ksecattrsynchronizable): "tvOS doesn't synchronize your app's keychain items through iCloud." | Our Apple TV app has no way to add an account and says accounts "sync to this Apple TV via iCloud Keychain" (`NoProvidersView.swift`). By Apple's page that can't work. The app has not been tested on a real Apple TV (epic m7h). |
| **Apple TV keeps only 500 KB for good.** The system may clear everything else ([tvOS guide, archived](https://developer.apple.com/library/archive/documentation/General/Conceptual/AppleTV_PG/index.html)). | Our files there may disappear. An empty Apple TV must never count as "the user deleted everything". The sync switch and device ID go into the part that stays. |
| **Android stores a favourite as `name\|stream address`** (`AccountManager.favoriteKey`). | Xtream logins sit in the favourites file, and a changed password already loses favourites today. This must change before any sync. |
| Custom playlist entries hold the full stream and logo address on both platforms. | They must be turned into references. |
| On iOS, the first account's channel IDs have no account in them, and each device picks its own "first" account (PR #55). | Local IDs can't go into the file as they are. |
| Both privacy texts say "There is no cloud sync". On iOS that is already wrong, because of the Keychain. | Both must change with the first release. |

## 3. How it works

1. **Each device writes one file of its own, and only that one.** It reads the files of all the others.
2. Each device **merges** all files with its own data and stores the result locally. If its own file is then out of date, it uploads a new one with the full merged result.
3. Every item has a **stamp** (when it was changed, and by which device). The newest stamp wins, item by item.
4. **Missing never means deleted.** Only a deletion made by the user is written down as one. Anything else that is missing comes back from the cloud.

No two devices ever write the same file, so they can't overwrite each other, and an old or broken app version can only spoil its own file. There is no server of ours and no shared file to lock.

```mermaid
flowchart LR
    L[Lists on this device<br/>only if all were read] --> M[Merge, newest stamp wins]
    C[Files of the other devices<br/>checked for completeness] --> M
    M --> S[Save on this device] --> U{Own file out of date?}
    U -->|yes| W[Upload own file]
    U -->|no| D[Done]
```

**When:** at launch, on return to the foreground (at most once a minute), 10 seconds after the last change, and on `Sync Now`. No push messages and no regular background job. Android finishes a waiting upload with one WorkManager job when there is a network; iOS finishes it in its short background time, or at the next launch.

**Deliberately simple:** files of devices no longer used and records of deletions are never cleaned up. Both are small. Revisit if a user has more than about 20 files.

## 4. Where it is stored

### Apple

| | Key-value store | iCloud Drive / app container | **CloudKit private database** |
|---|---|---|---|
| Size | 1 MB in total, 1,024 keys | User's iCloud space | 1 MB per record; files attached to a record don't count. User's iCloud space. |
| Apple TV | Yes | Apple's TV guide names only the other two as options | Yes |
| Conflicts | Newest write wins, the other is lost | File versions to resolve | Avoided by one record per device |
| Offline | Local copy | Local copy | Our own files are the local copy |
| Errors and "last synced" | No result per upload | Partly | Clear result and errors, such as "iCloud is full" |
| Private data | Apple: **don't store sensitive information**, it's unencrypted on disk | — | Files are encrypted by default |

**Choice: CloudKit**, one record per device with the data as an attached file, in our own zone. The key-value store is ruled out by the M3U logins, its size limit and its missing error reports. We call CloudKit directly. Apple's `CKSyncEngine` is built for many records and needs push; we don't need either.

Pages: [key-value store](https://developer.apple.com/documentation/foundation/nsubiquitouskeyvaluestore), [record limit](https://developer.apple.com/documentation/cloudkit/ckrecord), [attached files](https://developer.apple.com/documentation/cloudkit/ckasset), [encryption](https://developer.apple.com/documentation/cloudkit/ckrecord/encryptedvalues), [fetching changes](https://developer.apple.com/documentation/cloudkit/ckdatabase/recordzonechanges(inzonewith:since:desiredkeys:resultslimit:)), [TV options](https://developer.apple.com/library/archive/documentation/General/Conceptual/AppleTV_PG/iCloudStorage.html).

### Android

**Choice: the app data folder in the user's Google Drive**, one file per device, over the HTTP library we already have.

| Topic | Fact |
|---|---|
| Visibility | Hidden from the user and from other apps ([page](https://developers.google.com/workspace/drive/api/guides/appdata)) |
| Permission | `drive.appdata` only. Google lists it as **non-sensitive** (same page). It gives no access to the user's other files. |
| Google's check | **Not mandatory** for non-sensitive permissions. A lighter "brand verification" is needed to show our name and logo on the consent screen ([page](https://support.google.com/cloud/answer/13463073)). |
| Sign-in | No sign-in to our app. The user allows Drive access once through Google's `AuthorizationClient` (`play-services-auth`, new dependency). Later calls return a one-hour token without asking ([page](https://developer.android.com/identity/authorization)). |
| Background | The call accepts a plain app context ([reference](https://developers.google.com/android/reference/com/google/android/gms/auth/api/identity/Identity)). If Google wants to ask the user again, the job stops and the status says so. Working from a background job is **[unconfirmed]**. |
| Which account | Drive returns an account ID and email with this permission ([about.get](https://developers.google.com/workspace/drive/api/reference/rest/v3/about/get)). Kept on the device only. |
| Repeated first upload | Ask Drive for the file's ID first ([generateIds](https://developers.google.com/workspace/drive/api/reference/rest/v3/files/generateIds)), so a retry can't create a second file. |
| No Google Play services | The switch is disabled with a reason (§10). All else works. |
| APK outside Google Play | Needs its own entry in the Google console if its signing key differs (§13). |

## 5. Accounts

**Do accounts need to be in the iCloud file? Yes, without passwords.** Apple TV gets nothing from the Keychain, the app can't tell whether iCloud Keychain is on, and favourites need to name their account.

In the file an account is a **card**: ID, type, name, server, user name, on/off, channel-name setting, M3U address and guide address. Never a password or token.

| Device | Who decides about accounts |
|---|---|
| iPhone, iPad | **The Keychain.** A card never adds, edits or replaces a Keychain account by itself. It does three things: (a) says which account a favourite belongs to, (b) shows a "needs password" row for an account the Keychain doesn't have, (c) carries a deletion made by the user. |
| Apple TV | The file. Passwords typed on the TV stay in its own Keychain. |
| Android | The file. Passwords and tokens stay in the encrypted account store. |

- M3U accounts work at once on Apple TV and Android. On iPhone and iPad they come through the Keychain. If no account with that ID has arrived after the first complete merge, the row offers `Add`, so a late Keychain delivery never makes a duplicate.
- A password entered on a "needs password" row saves the account **under the card's ID**. The same account arriving later from the Keychain is then the same entry.
- With iCloud Keychain off, later edits to an account must be repeated on each iPhone and iPad. If the file carried them too, an older edit could overwrite a newer one.
- **Safety rule:** if a synced change alters the server or user name of an account that has a saved password, the device doesn't send the password there. It shows the new server and asks. Otherwise someone in the user's cloud account could redirect passwords to their own server.

**Required first: beads_mobilemusic-itzz.** Today each device saves the whole account list it read at launch. Proposed fix: one Keychain item per account, so adding on two devices can't collide and a deletion is a real deletion. For devices still on an older version, keep writing the old list too, read and merge it just before each save, and remember deleted IDs so that an old list can't bring them back. This must work with cloud sync off.

## 6. Naming accounts and channels

- **Account:** the ID from the device that first uploaded it. Before adding a card, a device compares it with its own accounts: same ID, or same type, server and user name (M3U: same address). On a match, it keeps its local ID and remembers the pair. Local downloads and tokens stay valid.
- If one side has two accounts with equal details, such as two browser sign-ins on one Audiobookshelf server, nothing is paired automatically.
- Two devices uploading the same account at the same moment end up with two cards. The smaller ID wins and the other becomes an alias, so all devices reach the same result.
- An account deleted and added again with the same details takes back its old ID, so its favourites return (compare beads_mobilemusic-4rct).
- **Channel:** account ID + the ID the server or playlist sent + the channel name, for display only. Never a local ID.
- **Station in a custom playlist:** the entry's own ID, which is the same on all devices.

| What a device has | What goes into the file |
|---|---|
| Local ID with an account in it | Account + sent ID |
| iOS ID without an account | The recorded first account (PR #55), only if certain |
| Xtream stream address | Account + stream number, if the address starts with the server and login of a known account |
| Any other address copied from a channel | The loaded channel with exactly that address |
| None of these is certain | **Stays on this device**, unchanged, and counts under `Not synced` (§10). Tried again after each complete load. |

M3U channels without a `tvg-id` get an ID computed from name and address. It is the same wherever the same M3U address is used.

## 7. Merging

| Case | Rule |
|---|---|
| Two devices add different things offline | Both stay. |
| Same item changed on two devices | Newest stamp wins. Equal stamps: the device with the smaller ID. |
| Order of favourites, loved songs, playlists, groups | The order is one value of its own. The newest reordering wins, and **never removes an item**. Items it doesn't know go to the end in the order they were added. |
| Deletion | Stored as "deleted at", and kept. An older copy can't bring the item back. Starring it again later does. |
| Playlist deleted on A, changed on B afterwards | The later change wins: the whole playlist returns. |
| Hidden groups | One entry per group name, shown or hidden, plus "show all groups". Accounts not loaded or without a password count as "not known yet", as in today's markers, so their groups aren't hidden by mistake. |
| A setting this version doesn't know | Left out, never reset. |
| Wrong clock | A stamp is never smaller than the highest one seen, plus one. Changes made after a sync therefore always win, whatever the clock says. Only truly simultaneous offline changes can be judged wrongly, and then one edit loses, not a list. |
| Newer app version's file | Unknown parts are ignored. If its format number is higher, the whole file is skipped with `Update the app` (§10). |
| Older app version's file | A missing part means "knows nothing about it", never "empty". |
| Partial or damaged file | Skipped as a whole, the others still count. On Android, size and checksum are compared with Drive's values. Files over 10 MB, addresses with unexpected schemes and stamps after the year 2100 are refused. |
| App closed during a merge | Local lists are saved first, the sync record last. The next sync repeats it with the same result. |

### When nothing is uploaded or deleted

| Situation | Behaviour |
|---|---|
| Phone still locked, or one list can't be read | No sync at all. Tried again after unlocking (existing `locked` state). |
| A list is damaged | It takes the cloud's version, and the damaged file is kept aside as today. The stand-in defaults are never uploaded. |
| Fresh install, first start, cleared Apple TV | The device **joins**: it takes everything from the cloud and adds its own items. Those count as added now, so an old deletion elsewhere can't remove them. Cloud settings win over this device's. |
| An account doesn't load, is off or has no password | Its favourites and stations stay, in the file too. |
| Accounts can't be read | No sync at all. |

Before a device joins for the first time, it keeps one copy of its lists. Delete All My Data removes it. There is no button to restore it in the first version.

## 8. What goes into the file

| Data | In the file | Never in the file |
|---|---|---|
| Xtream, Subsonic, Audiobookshelf account | Type, name, server **without login or query part**, user name, on/off | Password, access and refresh token, sign-in method details |
| M3U account | Address and guide address as they are, name, on/off | — |
| Favourite | Account, sent channel ID, channel name | Stream, logo and guide address |
| Custom playlist | Names, IDs, order, dates. Copied station: as a favourite. | Address and logo of a copied station |
| Typed or shared station (decision 3) | Name, address. If the address belongs to a known Xtream account, a reference instead. | Logo address if it has a login or query part |
| Loved song, iOS | Track ID, title, artists, cover address from the song service, channel name, date | Channel logo address |
| Loved song, Android | Artist, title, album, cover address from the song service, channel name, date | — |
| Groups | Names, shown or hidden, favourite, order | Internal markers with local IDs |
| Settings | The "synced" rows of §11 | All others |
| Device | Random ID made for sync, format number, app version | Device name, hardware ID, email |

Song covers are taken over only if they start with `https` and contain no login.

**How tests prove it (both platforms):**
1. **Marker test.** Every local field that can hold a secret gets a marker text: passwords, tokens, and logins in server, stream, logo and cover addresses. The finished file must not contain it, also not URL-encoded or in Base64. The only allowed places are M3U account addresses and typed stations.
2. **Fixed list.** The file has its own data types. A test compares all its field names with a written list, so a new field fails the test until someone decides on it.
3. **Settings list.** A test fails if a setting is in neither column of §11.
4. Logs and error messages never contain file content. The marker test covers the log too.

**What this protects against.** If someone gets into the user's Apple or Google account, or a cloud backup of it, they don't get the passwords of the three server types. They **do** see servers, user names, listening taste, and any login inside an M3U or typed address (risk: medium, accepted by the PO for M3U). Google can technically read the file. Apple encrypts it, and only with Advanced Data Protection does the user alone hold the keys. We can't read either.

## 9. A new device

**First start.** The welcome screen gets a second button: `Use My iCloud Data` / `Use My Google Drive Data`. On Apple devices it appears only if sync data exists.

**Accounts without a password** are listed with a key icon:

| Place | Copy |
|---|---|
| Account list | `My IPTV` · `Needs password` (browser sign-in: `Sign in again`) |
| Tapping it | `Enter the password for <user> on <server>.` · `Save`. Checked like a new account. |
| iPhone, iPad, extra line | `If you use iCloud Keychain, it may arrive by itself in a few minutes.` |
| Favourites and playlists, one row per account | `12 favorites from My IPTV appear after you enter its password.` · `Enter Password` |
| Nothing to show yet | `Your accounts are here. Enter a password to start listening.` |

Single greyed-out favourites are left out: one row says the same and is simpler.

**Apple TV.** The empty screen offers `Add Account` and, if sync data exists, `Use My iCloud Data`. `Add Account` works like on iPhone, for every account type the TV app plays, with the TV keyboard and dictation. M3U accounts that arrive through sync play at once. Others ask for their password (decision 4). Browser sign-in: `This account signs in through a browser. That isn't possible on Apple TV yet.` The current text about iCloud Keychain goes.

## 10. Screens, states and copy

`Settings → Cloud Sync`, directly below Accounts. On Apple TV, a section in Settings.

| Element | Copy |
|---|---|
| Switch | `Sync with iCloud` / `Sync with Google Drive` |
| Under it | `Keeps accounts, favorites, loved songs, playlists, groups and settings the same on your Apple devices.` (Android: `Android devices`) `Passwords aren't included. Enter them once on each device. M3U addresses sync as they are, even if they contain a login.` |
| iPhone, iPad only | `iCloud Keychain syncs your accounts separately, also when this is off.` |
| Turning on, if cloud data exists | `Combine with your synced data?` `Nothing is deleted. Settings from your other devices replace the ones here.` · `Combine` / `Cancel` |
| Turning off | `Everything stays on this device. Changes no longer sync.` · `Turn Off` / `Cancel` |
| Buttons | `Sync Now`, `Delete Synced Data…` |
| Offer, once, after the update | `New: Cloud Sync` `Keep your favorites and playlists the same on all your Apple devices.` · `Set Up` / `Not Now`. Not during playback in the car or first setup. |

| State | Status line |
|---|---|
| Off | `Off` |
| Working | `Syncing…` |
| Fine | `Last synced: 5 minutes ago` |
| Offline | `Offline. Changes sync later.` No alert. |
| Signed out of iCloud | `Sign in to iCloud in the Settings app to sync.` |
| Google access missing | `Google Drive needs your permission again.` · `Allow` |
| Cloud storage full | `Your iCloud storage is full. Nothing on this device is lost.` (Android: `Google storage`) |
| List can't be read | `Waiting until your data can be read.` |
| Newer format | `Another device uses a newer version. Update the app to sync with it.` |
| A file is damaged | `The data of one device can't be read. It is skipped until that device syncs again.` |
| Not synced | `3 stations stay on this device because their account isn't known.` |
| Cloud data deleted elsewhere | `Sync was turned off because the synced data was deleted. Everything on this device is still here.` · `Turn On Again` |
| Other cloud account | `This device synced with another iCloud account before.` · `Combine with This Account` / `Keep Sync Off` |
| No Google Play services | Switch disabled: `Cloud Sync needs Google Play services, which this device doesn't have.` |

Errors appear only here and as a small mark on the Settings row. Nothing pops up while listening. Status changes are read out by VoiceOver and TalkBack, and the icons have text.

### Turning off, deleting, switching

| Action | This device | Cloud | Other devices |
|---|---|---|---|
| Turn off | Keeps all. Deletions are still noted, so turning on again is correct. | Stays | No change |
| `Delete Synced Data` | Keeps all, sync off | All files deleted | Keep all, sync goes off with the message above |
| **Delete All My Data** (decision 2) | Emptied, sync off | All files deleted | As above. iPhones and iPads sharing a Keychain lose the accounts, as today; they show as "needs password" where a card exists. |
| Delete All My Data while offline | Emptied | Deleted at the next start online; until then `The copy in iCloud couldn't be deleted yet.` · `Try Again` | As above, later |
| Delete one account or Clear All Favorites, sync on | Gone | Noted as deleted | Gone. The question adds `Also on your other synced devices.` |
| Sign out of iCloud, remove Google access | Keeps all, sync pauses | Stays | No change |
| Switch to another cloud account | Keeps all, sync pauses and asks | Both stay separate until the user chooses | No change |
| User deletes the data in iCloud or Drive settings | Keeps all | Empty | All go off with the message |

**How a device notices:** its own file is gone although it uploaded one before. It then never uploads again by itself. The deleting device lists the cloud again until nothing is left, to catch an upload made at the same moment.

## 11. Settings

| Setting | Synced | Reason |
|---|---|---|
| Theme, artwork display | Yes | Taste |
| Channel grouping, channel and group sorting, sort prefixes | Yes | Same list everywhere |
| SiriusXM groups, source, refresh interval | Yes | Depends on the accounts, not the device. Not before the one-time migration has finished. |
| Live score updates, Prefer Live Scores | Yes | Taste |
| Podcast order, When an Episode Ends, audiobook speed | Yes | Listening habit |
| Music or streaming first in the car | Yes | Taste. Starts nothing. |
| Save audio when paused | Yes | Turned off because of a provider, so true everywhere |
| Text size | Device only | Depends on the screen and eyesight settings |
| Buffer duration | Device only | Depends on the network |
| Startup channel, On Reconnect and its station | Device only | Start sound by themselves (decision 5) |
| Offline Mode, delete episode after played | Device only | About downloads on this device |
| Repeat, shuffle | Device only | State of the player |
| Debug logging | Device only | Troubleshooting one device |
| Opened groups (Android) | Device only | State of a screen |
| Setup done, tips seen, migration flags, Audiobookshelf device ID | Device only | Internal |

Each setting is an item with its own stamp, so changing the theme on one device and the sorting on another keeps both. The SiriusXM groups and the sort prefixes are one value each.

## 12. Last played

Doesn't sync (decision 6). Each device keeps its own, and the car resumes what this phone played.

## 13. What the PO must do

**Apple**
1. In the developer account, turn on iCloud with CloudKit for the app's ID, which iOS and tvOS share, and create one container. Suggested: `iCloud.com.adagiostream.app`. Xcode may do this, and also adds the push capability, which we don't use ([page](https://developer.apple.com/documentation/xcode/configuring-icloud-services)). Renew the signing profiles, also for Xcode Cloud.
2. After our tests and **before the first release**, press `Deploy Schema Changes` in the CloudKit Console ([page](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema)). Without it, sync fails for every App Store user.
3. Register an Apple TV (beads_mobilemusic-7u7) so it can be tested on a real one.
4. Update the privacy policy and check the App Privacy answers.

**Google**
1. Create or choose a Google Cloud project and turn on the Drive API.
2. Branding: app name, logo, homepage, privacy policy link.
3. Audience: External. Add only `drive.appdata`. Then press **Publish app**: in Testing, only up to 100 listed users can connect ([page](https://support.google.com/cloud/answer/15549945)).
4. Create Android client IDs with the package name and the SHA-1 of the Play signing key. Add one for the key of APKs we hand out, and one for debug builds.
5. Optional, recommended: brand verification, so that the consent screen shows our name.
6. Update the privacy policy and the Play Data safety form. Data in the user's own Drive isn't end-to-end encrypted, so its exemption doesn't apply ([page](https://support.google.com/googleplay/android-developer/answer/10787469)).

## 14. Steps

**Finished first**

| Platform | What | Why |
|---|---|---|
| iOS | PR #53 (saved data can't be overwritten after a failed read) | Sync relies on knowing "unread" from "empty" |
| iOS | PR #55 with ts8c, mcef and 4rct fixed, and l760 looked at | A favourite under the wrong account would spread to every device |
| iOS | itzz (§5) | Accounts lost on one device disappear everywhere |
| Android | Favourites stored by account and channel instead of by address, with a copy of the old file. Needs a new issue. | Logins in favourites |

| Step | Content | iPhone, iPad | Apple TV | Android |
|---|---|---|---|---|
| 0 | The Android favourites change above. Useful alone: favourites survive a new password. | — | — | M |
| 1 | Groundwork without any network: references, deletion notes, file format, merge, all tests of §8. Users see nothing. | M | — | M |
| 2 | **First release:** accounts, favourites, loved songs, switch, status, deleting, new device, privacy texts, Apple TV add-account screen | L | L | L |
| 3 | Custom playlists, hidden and favourite groups | M | S | M |
| 4 | Settings | S | S | S |

Each step can be released alone, because a missing part in a file means "unknown", never "empty". The texts in §10 name only what already syncs.

**Could wait until after the first version, in this order:** settings, the one-time offer.
**Not planned:** last played (decision 6), iPhone to Android, sync while the app is closed, history or undo, choosing what to sync, a device list, downloads, podcast and book progress (their server does that).

## 15. Not confirmed

| Open point | How to settle it |
|---|---|
| Accounts don't reach a real Apple TV. Apple's page is clear, but nobody tried it with our app. | First test on an Apple TV, before step 2 |
| Where our files on Apple TV survive, and whether the app may write to their present folder at all | Same test |
| `AuthorizationClient` from a WorkManager job | Small trial in step 1. If not, upload only while the app is open. |
| Whether uninstalling the Android app deletes its Drive folder | Trial. Local data isn't affected. |
| Whether TestFlight uses the production CloudKit environment. Apple's page names only the App Store. | Trial, after deploying the schema |
| Whether our App Privacy answers must change for data in the user's private CloudKit | PO checks Apple's [definition](https://developer.apple.com/support/app-privacy-on-the-app-store) or asks Apple |
| What iOS does with our Keychain items when the user signs out of iCloud | Test. At worst the accounts show as "needs password". |

## 16. Acceptance criteria

Both platforms, unless noted:

- [ ] With sync off, nothing is sent and the app behaves as before. After the update it is off.
- [ ] Two devices add different favourites offline. After both sync, both have both.
- [ ] A favourite deleted on A stays deleted when B, offline for a month, comes back.
- [ ] A reorders while B adds and deletes: no item is lost, and all devices show the same order.
- [ ] Clock on A one year ahead or behind: changes made after a sync still win in the right order.
- [ ] Locked start, failed read, damaged file, fresh install, cleared Apple TV, account that can't load: no item disappears on any device, and no deletion is written.
- [ ] Upload or app stopped at any point: the next sync gives the same result as an undisturbed one.
- [ ] An old format and a newer format together: neither loses data.
- [ ] The marker, field-list and settings-list tests of §8 pass.
- [ ] Same account entered on two devices by hand before sync: one account, and all favourites play on both.
- [ ] Two accounts with the same stream numbers: each favourite plays from its own account on every device.
- [ ] An account without a password shows its row and copy. After the password is entered, its favourites appear without a restart.
- [ ] A changed server from the cloud never receives a saved password without a question.
- [ ] Delete All My Data, Delete Synced Data, signing out and switching accounts behave as in §10, online and offline, with a second device active.
- [ ] iOS: two iPhones with iCloud Keychain add and delete accounts at the same time, sync on and off. None is lost, none comes back, none is doubled.
- [ ] iOS: with iCloud Keychain off, a password account shows `Needs password` and works after entry.
- [ ] Apple TV (real device): an account added on the TV plays; a synced M3U account plays; a synced password account plays after entry; all still work after a restart.
- [ ] Android: no Google Play services, permission refused, permission withdrawn later. The app works and the status is right.
- [ ] Listening to 20 stations in a row causes no upload.
- [ ] Both privacy texts describe the sync.
