# Spec: login-free channel IDs for M3U channels without tvg-id

Status: draft for PO approval · 2026-12-24 · Owner: IT architect (security-engineer input)
Decision: PO 2026-12-24 on beads_adagio-s1ec ("build it ... so a password change keeps favourites").
Related: parity-2ul (ID lets an M3U password be guessed offline), parity-qu3 (account scoping), parity-wew.7 (import), cloud sync (fyqd/ryjn).
Platforms: both. Paired beads use the label `parity:m3u-channel-id`.

## Problem

An M3U channel without a `tvg-id` gets the ID `UUIDv3(MD5("<name>|<full stream address>"))`:
- iOS: `M3UParser.stableID`.
- Android: `M3UParser.parseExtInf`, `UUID.nameUUIDFromBytes`.

The address often holds the login (`/live/<user>/<pass>/123.ts`, `?username=&password=`). This causes two problems:
1. When the password changes, every saved reference to these channels stops matching.
2. The ID is an unsalted fast hash of a login, so the login can be guessed offline (parity-2ul). The iOS export writes it out as is.

## 1. The new ID

**Inputs**
- `name`: the same name the legacy ID uses today, unchanged. That is `tvg-name` when it isn't blank, otherwise the display name.
- `address`: the stream address as the parser has it.

**Address key.** This is a plain string algorithm. Do not use URLComponents or OkHttp `HttpUrl`: they re-encode differently, and the result must match byte for byte.
1. Trim ASCII space, tab, CR and LF from both ends.
2. Cut the string at the first `?` or `#`. This drops the whole query (`username`, `password`, `token`, `expires`, MAC, …) and the fragment.
3. If `://` is present, drop everything up to and including it. This drops the scheme, so an http→https move keeps the ID.
4. The authority is everything up to the first `/`, or the whole rest if there is none. The path is from that `/` on, or empty.
5. Drop the authority up to and including its last `@` (the `user:pass@` part). Lower-case ASCII `A–Z` only. Keep the port exactly as written.
6. `last` = the text after the path's final `/`. It is empty when there is no path or the path ends in `/`.
7. `key = authority + "/" + last`.

**What is kept and what is dropped**
- Kept: host, explicit port, and the last path segment. For Xtream streams that segment is the stream number (`12345.ts`).
- Dropped: scheme, userinfo, all query parameters, the fragment, and every path segment except the last. That covers the Xtream `/<user>/<pass>/` pair in both its `/live/u/p/N` and `/u/p/N` forms, plus any `/token/` path segments.
- This is close to what the iOS export already keeps of a stream address: scheme, host, port, and the last segment when it's a stream number.

**Hash**
`ID = "m3u2-" + lowercase hex of the first 16 bytes of SHA-256(UTF-8("m3u2" 0x00 name 0x00 key))`
- Use explicit UTF-8 (`Charsets.UTF_8` on Android).
- Do not apply Unicode normalisation.
- The `m3u2-` prefix keeps these IDs apart from legacy UUIDs and real tvg-ids, and leaves room for a v3 later.

**Duplicates.** The existing "first keeps the ID, later ones get `#2`, `#3`…" pass runs unchanged on the new IDs, on both platforms.

**Account scope.** This is also unchanged. iOS adds its scope prefix (`<UUID>:`, or none for the unprefixed login). Android adds `<accountId>:`. This spec changes only the sent part.

**Salt: none.**
- The ID is built only from things that are not secret: the name, host, port and last segment. All of these are already shown in exports and on screen. A salt would protect nothing.
- A salt would also break the cross-platform and cross-device equality that export, import (parity-wew.7) and cloud sync rely on.
- A per-install key belongs only to Android's kept copy of old favourites (cahj item 4, out of scope). If that is built later, it must never feed the channel ID.

**Security invariant.** The ID input must never contain the scheme, userinfo, query, or any path segment but the last. Code review checks this, and the fixtures in section 7 enforce it.
- Residual risk: a provider that puts a long-lived secret in the *last* path segment (`http://host/<secret>`). Real providers don't do this for passwords. Rotating tokens there only make the ID unstable, as they are today.
- Legacy IDs are only ever computed in memory during migration. They are never logged and never newly stored.

## 2. Collisions

Two channels in one playlist collide only when they have the same name, the same host:port and the same last segment. In practice that means the same stream listed under two logins, or with two tokens.
- The existing `#n` pass tells them apart **by playlist order**. The first keeps `m3u2-…`, the next gets `…#2`.
- If the provider later reorders those twins, their favourites swap. Accepted: twins with the same name, host and stream number are almost always the same station.
- No other attribute is mixed in. In particular, group is left out because providers reshuffle groups often.
- No error is shown and no favourite is dropped.

## 3. Migration (on every successful channel load, from the first launch after the update)

1. **Two IDs per channel.** For each channel without a tvg-id, the parser yields:
   - the new ID;
   - `legacyID`, exactly what the current release produces, including its own `#n` pass over the legacy list.

   `legacyID` lives in memory only.
2. **Mapping.** For each account that loaded successfully with at least one channel, build `scoped(legacyID) → scoped(newID)`.
   - Also map a bare (unprefixed) legacy ID to the bare new ID, but only when every loaded channel with that legacy sent ID gives the same new sent ID. iOS uses bare keys for pre-scope `olderIDs`.
   - iOS: the unprefixed account's own mapping is already bare, and it beats the agreement rule. When that account loaded the channel, its bare `legacyID → newID` is used even if other accounts disagree; the agreement rule only adds bare keys no account's own mapping covers. (A bare key resolves to the unprefixed account's channel first, so this keeps what it showed.)
   - Leave out accounts that failed, were skipped, or are off.
3. **Rewrite** every stored channel-ID reference that *exactly* equals a mapped key. Order is kept. If the new key is already present, the rewritten duplicate collapses into the first occurrence; this is the only case where an entry is removed. Unmapped keys are left untouched and stay in place, never dropped (standing PO rule). Stores per platform:

| Store | iOS | Android |
|---|---|---|
| Favourites | `favorites.json` (`favoriteOrder`) | favourites entries. Rewrite line 1 (ID) **and** line 4 of the finder (sent ID), otherwise rematch after a re-add fails. Leave `old:N` / kept-copy entries alone. |
| Startup stream | `settings.startupStreamID` | `settings.startupStreamID` |
| Car resume station | `carPlayReconnectSpecificChannel.channelID` | `carResumeStation.id` |
| Last played | `LastPlayedItem.channel(id)` and `lastPlayedChannelID` | `LastPlayed.Channel(channelId)` |
| Custom playlist entries | `sourceChannelID` (stored only) | `sourceChannelID` (read by `favoriteKey`) |
| ID record | `ChannelIDRecord.olderIDs`. Write it **first**, before the stores that resolve through it. | — |

   Not keyed by channel ID, so no change: hidden and enabled groups and favourite groups (by group name), loved songs (by channel name), EPG keys (in memory, rebuilt each load), and SXM/ESPN matches (rebuilt each load). Neither app has a "recently played" list beyond last played, and neither has a per-channel hide.
4. **Crash safety and idempotence.**
   - Each store is written atomically: iOS `.atomic`, Android `SafeFiles` temp + `ATOMIC_MOVE`.
   - The rewrite is a pure function of (stored keys, loaded channels). A rewritten key never matches a legacy key again. Running it twice changes nothing.
   - A crash between stores leaves the rest for the next load.
   - No "migration done" flag. The reconcile is cheap (one MD5 per channel and some map lookups) and keeps running. Removing the legacy path is a later, separate decision.
5. **Guards (P1).**
   - Never write a store that couldn't be read. Reuse `canSave`/`unreadable` on iOS and `favoritesUnread` / `accountsUnreadable` / playlists-loaded on Android.
   - Never derive anything from a failed or empty load.
   - The rewrite never shrinks a store except through the duplicate collapse in step 3.

## 4. Unchanged

- **Channels with a tvg-id** keep the tvg-id as their ID. This includes `#n` duplicates, because the legacy and new `#n` passes give tvg-id channels the same result.
- **Xtream accounts** keep their numeric `stream_id`.
- Navidrome is not affected.

## 5. Edge cases

| Case | Behaviour |
|---|---|
| Password changed *before* the first load after the update | The legacy ID computed from the new address doesn't match the stored one. Those keys stay stored but hidden, the same outcome as today. From then on, password changes are harmless. (Q2) |
| Same playlist on two accounts | Each account's channels map within its own scope. iOS accounts with the same login share a scope, so they produce the same mapping. Android maps per `accountId`. |
| Playlist fails to load | No mapping for that account. Its keys stay legacy until a later successful load, and other accounts migrate normally. |
| Empty load (0 channels, or a failed parse) | Counts as failed: no mapping, nothing written. **Favourites are never wiped.** |
| Account off / disabled | Migrates when it next loads. |
| Several devices | Each device migrates its own data. The same channel gets the same sent ID on every device and on both platforms. A device still on the old version keeps legacy keys, and the same reconcile maps them once they arrive (later import or sync). |
| Downgrade (TestFlight / sideload) | The old version doesn't know `m3u2-` keys, so those favourites hide there. They are kept and come back on re-update. |
| Twin channels reordered | Favourites swap between twins (section 2). |

## 6. Screens and copy

- No change and no new copy. The migration is silent.
- Log only counts, for example "channel IDs updated: 12". Never log IDs or addresses.

## 7. Acceptance criteria and shared fixtures

- AC1: Both apps produce the fixture IDs below byte for byte, as unit tests on the ID function, and on the parser for #12.
- AC2: Change only the password in an M3U account's stream addresses (Xtream path or query form) and reload: favourites, startup stream, car resume station and last played still resolve.
- AC3: After the update, a user with legacy favourites sees the same favourites on first load. Re-running the load changes no store (idempotence test).
- AC4: Simulate a crash after the first store write: the next load completes the rest with no duplicates and no loss.
- AC5: A failed, empty or unreadable load writes nothing. Unmapped legacy keys survive 10 loads.
- AC6: Test that no fixture's ID input (the key) contains `alice`, `s3cret`, `n3wPass`, `token` or `XYZ`.
- AC7: tvg-id and Xtream channel IDs are identical before and after.

| # | name | stream address | key | expected ID |
|---|---|---|---|---|
| 1 | `BBC One` | `http://example.com:8080/live/alice/s3cret/12345.ts` | `example.com:8080/12345.ts` | `m3u2-7154ef3cf5ff759b277311f540abbf07` |
| 2 | `BBC One` | `http://example.com:8080/live/alice/n3wPass/12345.ts` | same as #1 | `m3u2-7154ef3cf5ff759b277311f540abbf07` |
| 3 | `BBC One` | `http://example.com:8080/alice/s3cret/12345` | `example.com:8080/12345` | `m3u2-b3c25bd68bee642f8f03e4d654d5c73b` |
| 4 | `Jazz FM` | `http://Example.COM/get.php?username=alice&password=s3cret&stream=7` | `example.com/get.php` | `m3u2-479717e6cde055887d2f82a1923bbeaf` |
| 5 | `Jazz FM` | `https://example.com/get.php?username=alice&password=other&stream=7` | same as #4 | `m3u2-479717e6cde055887d2f82a1923bbeaf` |
| 6 | `Radio X` | `https://alice:s3cret@radio.example.org:8443/stream.mp3` | `radio.example.org:8443/stream.mp3` | `m3u2-1fefbb1ad5fee620fbe6470c298308ee` |
| 7 | `Radio X` | `https://radio.example.org:8443/stream.mp3` | same as #6 | `m3u2-1fefbb1ad5fee620fbe6470c298308ee` |
| 8 | `CDN News` | `https://cdn.example.net/hls/tok_abc123/index.m3u8?token=XYZ&expires=1#t=0` | `cdn.example.net/index.m3u8` | `m3u2-74fcbfa414280a6e72ef6a7cdcea911e` |
| 9 | `Bare` | `http://radio.example.org:8000` | `radio.example.org:8000/` | `m3u2-634a1ba32d82d47998cc05d53cb53313` |
| 10 | `Slash` | `␠␠http://radio.example.org/live/␠␠` (two leading and two trailing spaces) | `radio.example.org/` | `m3u2-6852dc93618c6b66e62ddee644e57769` |
| 11 | `Ö1 Klassik` | `http://ice.example.at/oe1.mp3` | `ice.example.at/oe1.mp3` | `m3u2-063c1dd9effa755867934363fe974caa` |
| 12 | `News` ×2 | `http://example.com:8080/live/alice/p1/5.ts`, then `…/live/bob/p2/5.ts` | `example.com:8080/5.ts` | `m3u2-b1092e8be1f0322b44e12cc0fc992757`, then `…757#2` |

Legacy fixtures for the migration tests. These are what the current release produces, and they must still be reproduced:
- #1 → `c3e50abc-d4d8-36ec-8bc0-86344c6b30a0`
- #2 → `6c759b9a-e772-3f2b-a0e7-b6915ea133d8`

Migration test: a store holding `<scope>c3e50abc-…` plus an unrelated unknown key, loaded with playlist #1, ends as `<scope>m3u2-7154…` plus the unknown key, unchanged.

## 8. Out of scope

- The other cahj leftovers on s1ec: (2) a hidden entry while a twin with the same login fails; (3) a failing playlist whose streams sit on a CDN; (4) a per-install key for Android's kept copy; (5) re-conversion when deleting `favorites.json` fails; (6) trimming the kept copy after corruption.
- Android `old:N` address-keyed favourites still break on a password change (they come from cahj).
- Custom playlist entries store the full `streamURL`, so after a password change the *entry* stops playing even though its `sourceChannelID` migrates. This needs its own bead.
- Keeping favourites when the provider changes host or domain, or the output format (`.ts` ↔ `.m3u8`).
- The iOS/Android scope-prefix differences (parity-qu3).
- The import flow itself (parity-wew.7).

## 9. Open questions for the PO

1. **Q1: iOS export and unmapped legacy IDs.** After migration, legacy IDs that couldn't be mapped still sit in iOS favourites, and the iOS export writes favourite IDs out raw. Android exports only names. Should the iOS export leave out legacy-shaped IDs (UUID v3 of an M3U channel)? *Recommended: yes.* They match nothing anywhere, and leaving them out closes parity-2ul for exports.
2. **Q2: password changed before the first load after the update.** Android could rescue these favourites through its stored finder (host + login hash + name). iOS stores only IDs and can't. Should Android do the rescue? *Recommended: no.* It's a rare timing edge, it would create a parity gap, and the user re-favourites once.
