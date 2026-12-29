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
    /// The buffer setting's range in seconds (parity-t68.62). tvOS keeps its 1 s choice.
    #if os(tvOS)
    public static let bufferDurationRange: ClosedRange<TimeInterval> = 1...15
    #else
    public static let bufferDurationRange: ClosedRange<TimeInterval> = 2...15
    #endif

    /// Filenames in app-support storage and account keys in the Keychain.
    /// Do NOT rename these — they identify persisted user data.
    public enum StorageKeys {
        public static let providers = "providers.json"
        /// parity-373: this device's own copy of the account list, never synced.
        static let providersOnThisDevice = "providers.json.thisDevice"
        public static let favorites = "favorites.json"
        static let channelIDs = "channelIDs.json"
        public static let settings = "settings.json"
        public static let enabledGroups = "enabledGroups.json"
        public static let favoriteGroups = "favoriteGroups.json"
        public static let savedSongs = "savedSongs.json"
        public static let customPlaylists = "customPlaylists.json"
        /// SQLite database file for the Navidrome library cache + download index.
        public static let navidromeCache = "navidrome.sqlite"
    }

    /// Time-shift buffer tunables (docs/design/time-shift-buffer.md). The
    /// times are shared with Android.
    public enum TimeShift {
        /// Delay never exceeds this; the buffer is a rolling window of it.
        public static let maxDuration: TimeInterval = 120
        /// A smaller delay counts as live, a smaller saved buffer as none.
        public static let minDuration: TimeInterval = 2
        /// Capture stops and the buffer is discarded after this long paused.
        public static let idleLimit: TimeInterval = 15 * 60
        /// Kept beyond the window and the player's cushion.
        public static let slack: TimeInterval = 10

        /// No data for this long counts as a drop (HLS: three target durations).
        public static let stallLimit: TimeInterval = 10
        /// Wait before the retry of a capture that dropped while paused or behind.
        public static let retryDelay: TimeInterval = 2
        /// A retry that received less than this didn't recover.
        public static let minRetryBytes: Int64 = 4096
        /// Longest wait for an answer when reconnecting.
        public static let reconnectTimeout: TimeInterval = 10
        /// A longer silence than a stall and this means the app was asleep.
        /// HLS needs up to three answers: playlist, variant and segment.
        public static let reconnectAllowance: TimeInterval = 35

        /// A station that hasn't shown its format by then goes to the player as is.
        public static let probeBytes = 65_536
        public static let probeTime: TimeInterval = 5
        /// So does one the player makes no sound of in its buffer time plus this.
        public static let silentStartAllowance: TimeInterval = 5
        /// A response with a length up to this is a file, not a live stream.
        public static let maxFileBytes: Int64 = 1 << 30
        public static let maxPlaylistBytes = 1 << 20
        public static let maxRedirects = 20

        /// Unread audio above this moves from memory to disk.
        public static let maxMemoryBytes: Int64 = 4 << 20
        /// Unread audio above this while live: the server sends faster than
        /// real time, so it isn't a live stream.
        public static let maxUnreadBytes: Int64 = 32 << 20
        /// Hard cap on the window (two minutes at about 8 Mbps). A faster
        /// stream keeps less time.
        public static let maxBytes: Int64 = 128 << 20
        /// Nothing is saved when the disk has less than this left.
        public static let minFreeBytes = 64 << 20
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
