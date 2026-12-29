# Privacy Policy

**Adagio Stream**
Last updated: December 29, 2026

## Overview

Adagio Stream is an IPTV audio streaming app. Your privacy is important to us. This policy explains what data the app handles, how it is used, and your rights regarding that data.

**Adagio Stream does not collect, store, or transmit any personal data to us.** The app does not include analytics, advertising, crash reporting, or tracking of any kind.

## Data Stored on Your Device

All data is stored on your device, and your accounts also in iCloud Keychain if you use it. Nothing is ever transmitted to us. We have no access to it.

- **Provider credentials** — Server URLs, usernames, and passwords you enter for Xtream Codes, Navidrome/Subsonic, and Audiobookshelf accounts are stored securely in the iOS Keychain. If you use iCloud Keychain, they sync to your other Apple devices. M3U accounts store only the playlist URL, which can include a login, and it syncs the same way.
- **Favorites and playlists** — Your favorited channels, loved songs, custom playlists, and favorite groups are stored locally.
- **Preferences** — App settings including appearance, sort order, buffer duration, text size, and last played channel.
- **Cached images** — Channel logos and artwork are cached on your device to improve performance.
- **Debug logs** — When enabled by you in Settings, the app writes diagnostic logs to your device. These logs automatically redact credentials (passwords and usernames are masked). Logs may contain channel names, server hostnames, and connection timing. Debug logging is off by default and logs are never transmitted unless you explicitly share them.

## External Services

The app connects to the following external services during normal use:

### Services You Configure

- **Streaming providers** — The app connects to streaming servers that you configure (M3U URLs, Xtream Codes providers). Your credentials are sent directly to these servers to authenticate and retrieve channel data. We do not operate, control, or have access to these servers. Your use of these services is subject to their respective terms and privacy policies.

### Third-Party APIs

The app queries the following public APIs to enhance your experience. No personal data, device identifiers, or account credentials are sent in these requests.

- **ESPN.com API** — Used to retrieve live sports scores for matched sports channels. Only public scoreboard endpoints are queried. No user data is sent.
- **xmplaylist.com API** — Used to retrieve track metadata (song titles, artist names, artwork) for SiriusXM channels. Only channel identifiers are sent. No user data is included.

All third-party API requests include only a generic app user-agent header (`AdagioStream/1.0`). No cookies, device identifiers, or personal information are transmitted.

## Tracking and Analytics

- No analytics or telemetry SDKs are included.
- No advertising SDKs are included.
- No device identifiers (IDFA, fingerprinting, etc.) are collected or transmitted.
- The app's privacy manifest declares `NSPrivacyTracking = false` with no tracking domains and no collected data types.

## Data Sharing

We do not collect, sell, share, or transfer any personal data to third parties.

## Your Data Rights

Under GDPR and similar privacy regulations, you have the following rights:

- **Right to access** — Your data is stored on your device, and your accounts also in iCloud Keychain if you use it. You can view your accounts, favorites, playlists, and settings directly in the app.
- **Right to data portability** — You can export all your data from Settings.
- **Right to erasure** — You can delete all app data from Settings, which also removes your accounts from iCloud Keychain, or by uninstalling the app. iOS may keep Keychain entries after the app is uninstalled; Delete All My Data removes them.
- **Right to rectification** — You can edit or update your provider accounts, favorites, and preferences at any time within the app.

## Data Retention

Your accounts (server addresses, usernames, passwords, and M3U playlist addresses, which can include a login) sync through iCloud Keychain, end-to-end encrypted by Apple, if you use it. Audiobookshelf sign-in tokens stay on each device. Everything else is stored on your device only. Nothing goes to us, and there is no server-side storage. Data persists until you delete it within the app or uninstall the app.

## Children's Privacy

Adagio Stream does not knowingly collect any personal information from children.

## Changes to This Policy

We may update this privacy policy from time to time. Any changes will be reflected on this page with an updated date.

## Contact

If you have questions about this privacy policy, please contact us at:

**curt@lecaptain.org**
