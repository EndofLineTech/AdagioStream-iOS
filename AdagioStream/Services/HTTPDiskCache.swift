import Foundation

/// Request URLs carry logins (Subsonic u/t/s, Xtream username/password, stream URLs), so no
/// HTTP response is kept on disk (beads_mobilemusic-j9ct). Called first thing in each app's init.
enum HTTPDiskCache {
    static func install() {
        // URLSession.shared and every `.default` configuration use this one.
        URLCache.shared = URLCache(memoryCapacity: URLCache.shared.memoryCapacity, diskCapacity: 0, directory: nil)
        Task.detached(priority: .utility) { purgeOnce() }
    }

    /// Empties the Cache.db older builds left, once. Through a disk-backed cache at the default
    /// location: the memory-only `URLCache.shared` doesn't reach the file.
    static func purgeOnce(defaults: UserDefaults = .standard) {
        let key = "httpCache.purge.j9ct"
        guard !defaults.bool(forKey: key) else { return }
        URLCache(memoryCapacity: 0, diskCapacity: 10_000_000, directory: nil).removeAllCachedResponses()
        defaults.set(true, forKey: key)
    }
}
