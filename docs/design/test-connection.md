# Test Connection (iOS): Parity Spec

**Status:** Spec, ready for engineering for Navidrome and Audiobookshelf
**Bead:** parity-t68.11 (gap:ios). Size: **S**. Straight copy for those two types. M3U and Xtream have nothing to copy.
**PO decision (2026-12-18):** copy Android's behavior from a short spec and merge after review.
**Audience:** iOS engineers, QA

Code was read at iOS `origin/dev` e15577c and Android `origin/main` 17470dd.
Android paths are under `app/src/main/java/com/adagiostream/android/`, and iOS
paths are under `AdagioStream/`.

---

## 1. What the apps do today

**The bead is wrong in both directions.** It says Android tests every account
type and iOS checks only Navidrome. The code says:

| Account type | Android test button | Android check on Save | iOS test button | iOS check on Save |
|---|---|---|---|---|
| M3U | None | **None** | None | Loads channels, rejects an empty list |
| Xtream | None | **None** | None | Loads channels, rejects an empty list |
| Navidrome | `Test Connection` | Save needs a passed test | None | Pings the server |
| Audiobookshelf | `Check Server`, then `Test Connection` | Save needs a passed test | None | Signs in and lists libraries |

Android: `ui/screens/accounts/AddAccountScreen.kt:219-296` (M3U and Xtream
forms), `:310-312` (Save rule), `:336-417` (Navidrome), `:427-594`
(Audiobookshelf), `:598-638` (result), and `AddAccountViewModel.kt:220-313,
431-491`. iOS: `Services/ProviderManager.swift:204-282`.

## 2. What iOS should do

Add a `Test Connection` button below the password field on the **Navidrome** and
**Audiobookshelf** forms, in both places they exist:
- `Views/Provider/AddProviderView.swift:256-291, 293-397` (add and edit)
- `Views/Setup/WelcomeSetupView.swift` (first-run setup)

iOS doesn't need a `Check Server` button. It already checks an Audiobookshelf
server's sign-in options as you type (`AddProviderView.swift:533-567`).

| State | Show |
|---|---|
| Idle | `Test Connection`. Disabled while the server, username or password is blank. |
| Testing | Spinner and `Testing…`. Button and fields disabled. |
| Success | Check icon and `Connection successful` |
| Error | Error icon and the message |

- Any change to the server, username, password or account type returns to Idle
  and cancels a running test. Changing the display name doesn't.
- Leaving the form cancels the test.
- Editing a saved account starts at Idle.
- Testing never saves anything.
- Save works as it does today, with its own check (see Q2).

**Error copy.** Use the messages iOS already shows on Save
(`Services/NavidromeAPI.swift:77-96`, `Services/AudiobookshelfAuth.swift:104-113`),
so testing and saving never describe one problem in two ways. Android's wording
differs slightly. Aligning it is not part of this work.

**VoiceOver.** Announce the result when it arrives. Read the result row once:
the icon is hidden and the text is read.

## 3. Edge cases

| Case | Behavior |
|---|---|
| **Editing an Audiobookshelf account** | `AudiobookshelfAuth.login()` stores tokens in the Keychain under the account ID (`:171-211`). Don't use a temporary ID and clean up afterwards, because a cancelled sign-in can write its token after the cleanup. Instead build the test's `AudiobookshelfAuth` with in-memory `loadTokens`, `saveTokens` and `clearTokens` closures (its `init` takes all three, `:145-153`; `loadTokens` returns nothing and the others write to a local variable). Nothing reaches the Keychain, so the saved sign-in is untouched. |
| Editing: is the password filled in? | Yes. `populateFromEditing()` copies the saved password into the field (`AddProviderView.swift:703-717`), so the button is enabled and tests the saved details. If the field is blank (for example a token-only SSO account), the button stays disabled as for any blank field. |
| Audiobookshelf account that signs in with SSO | No password to test, so hide the button. The sign-in itself is the test. |
| Server offers only SSO | Hide the button |
| Device offline | The normal unreachable message. The form keeps its values. |
| Server never answers | Fails at the existing 15 s timeout |
| Double tap | One request |
| `http://` address | The existing warning stays. Testing is allowed. |

## 4. Acceptance criteria

- [ ] AC1: The button appears on the Navidrome and Audiobookshelf forms in Settings and first-run setup.
- [ ] AC2: It is disabled with any required field blank, and while testing.
- [ ] AC3: Correct details show `Connection successful`. Wrong password, unreachable host and wrong kind of server each show their own message.
- [ ] AC4: Editing a tested field clears the result.
- [ ] AC5: Testing doesn't create, change or sign out of any account. This is checked for an existing Audiobookshelf account, for success, failure and cancel, using in-memory token closures.
- [ ] AC6: A test never reads or writes the Keychain. A unit test passes in-memory closures and checks that they, not the Keychain, were used, including when the test is cancelled mid sign-in.
- [ ] AC7: Save still works without a test and still rejects bad details.
- [ ] AC8: VoiceOver announces the result once.

## 5. Files and conflicts

The two form views, plus one small shared view and test function so the forms
don't each get a copy. Reuse `NavidromeAPI.ping()` (`:139`).

No player, now-playing or playback Settings changes. Safe alongside the
time-shift and sleep-timer work.

## 6. Needs a PO decision

| # | Question | Recommendation |
|---|---|---|
| Q1 (parity-t68.22) | Add the button for M3U and Xtream too? Android has none, so it would be a new feature on both apps. | **No.** iOS already checks these on Save. Instead, file a gap for Android, which saves them with no check at all. |
| Q2 (parity-t68.22) | Should iOS block Save until a test passes, as Android does? | **No.** iOS checks on Save already, so this would only add a step. |

The work in §2 can be built without either answer.
