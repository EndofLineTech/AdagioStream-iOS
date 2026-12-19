import Foundation

/// App-wide constants shared between the iOS and tvOS Adagio Stream apps.
///
/// `StorageKeys` strings are byte-identical to the pre-extraction iOS
/// values — they are on-disk filenames AND keychain account keys; renaming
/// any of them silently orphans existing user data.
public enum Constants {
    /// Display name used in user-facing strings.
    public static let appName = "Adagio Stream"

    /// Default audio buffer length in seconds.
    public static let defaultBufferDuration: TimeInterval = 5.0
    /// Old default kept only so the one-time migration in SettingsViewModel
    /// can recognize unmodified-from-old-default values and bump them up.
    public static let legacyDefaultBufferDuration: TimeInterval = 2.0

    /// Filenames in app-support storage and account keys in the Keychain.
    /// Do NOT rename these — they identify persisted user data.
    public enum StorageKeys {
        public static let providers = "providers.json"
        public static let favorites = "favorites.json"
        public static let settings = "settings.json"
        public static let enabledGroups = "enabledGroups.json"
        public static let favoriteGroups = "favoriteGroups.json"
        public static let savedSongs = "savedSongs.json"
        public static let customPlaylists = "customPlaylists.json"
        /// SQLite database file for the Navidrome library cache + download index.
        public static let navidromeCache = "navidrome.sqlite"
    }

    /// Time-shift buffer tunables.
    public enum TimeShift {
        /// Delay never exceeds this; the buffer is a rolling window of it.
        public static let maxDuration: TimeInterval = 120
        /// A smaller buffer is treated as none.
        public static let minDuration: TimeInterval = 2
        public static let minBytes: Int64 = 4096
        /// Capture stops and the buffer is discarded after this long without playing.
        public static let idleLimit: TimeInterval = 15 * 60
        /// Wait before the single retry of a dropped capture.
        public static let retryDelay: TimeInterval = 2
        /// A longer hole in arriving data (app suspended) freezes the buffer.
        public static let maxGap: TimeInterval = 20
        /// Longest wait for data at the live edge before rejoining live.
        public static let maxStarvation: TimeInterval = 5
    }

    /// Xtream Codes provider URL conventions.
    public enum XtreamCodes {
        public static let apiPath = "/player_api.php"
        public static let livePath = "/live"
        public static let defaultStreamExtension = "ts"
    }

    /// App Group / ShareExtension handoff. Do NOT rename — the app group ID
    /// is also declared in each target's entitlements, and the key is a
    /// cross-target UserDefaults(suiteName:) contract between the main app
    /// and ShareExtension.
    public enum AppGroup {
        public static let identifier = "group.com.adagiostream.app"
        public static let pendingSharedURLsKey = "pendingSharedURLs"
    }
}
