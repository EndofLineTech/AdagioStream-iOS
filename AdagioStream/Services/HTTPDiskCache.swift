import Foundation

/// Request URLs carry logins (Subsonic u/t/s, Xtream username/password, stream URLs), so no
/// HTTP response is kept on disk (beads_mobilemusic-j9ct). Called first thing in each app's init.
enum HTTPDiskCache {
    static func install() {
        // URLSession.shared and every `.default` configuration use this one. A fixed memory size:
        // reading the old shared cache's would open its disk store.
        URLCache.shared = URLCache(memoryCapacity: 512_000, diskCapacity: 0, directory: nil)
        Task.detached(priority: .utility) { purgeOnce() }
    }

    /// The default disk cache's files; nothing else in that folder is ours to delete.
    static let cacheFiles = ["Cache.db", "Cache.db-wal", "Cache.db-shm", "fsCachedData"]

    /// Deletes the Cache.db older builds left, once. The files themselves go: emptied rows can
    /// still sit in SQLite free pages and the WAL. Done only when every file is gone.
    static func purgeOnce(defaults: UserDefaults = .standard, directory: URL? = defaultCacheDirectory) {
        let key = "httpCache.purge.j9ct"
        guard !defaults.bool(forKey: key), let directory else { return }
        let fm = FileManager.default
        for name in cacheFiles {
            let url = directory.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
        }
        guard cacheFiles.allSatisfy({ !fm.fileExists(atPath: directory.appendingPathComponent($0).path) }) else { return }
        defaults.set(true, forKey: key)
    }

    static var defaultCacheDirectory: URL? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent(id)
    }
}
