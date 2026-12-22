// MARK: - Audiobookshelf Offline Progress Sync Queue (E3 / mkj.2)
//
// While offline (or when a server sync fails), audiobook progress is appended
// here instead of hitting `/api/session/{id}/sync`. On reconnect the queue is
// flushed in ONE `PATCH /api/me/progress/batch/update` request (bare JSON
// array). Only the latest position per book is kept — a book listened to across
// several offline sessions collapses to one update, which is all the server
// needs (last-writer-wins on `lastUpdate`).
//
// The queue persists to disk so pending progress survives an app relaunch
// before connectivity returns. The dedup/merge logic is pure and unit-tested;
// disk + network are thin wrappers around it.

import Foundation

/// Persisted, deduped queue of offline audiobook progress updates.
public actor ABSProgressSyncQueue {

    public static let shared = ABSProgressSyncQueue()

    private let fileURL: URL
    private var pending: [ABSProgressUpdate] = []
    /// The stored updates are in `pending`. Until then (a locked device) nothing is saved.
    private var isLoaded = false
    /// `removeOutdated` calls made before the file could be read, applied to what it holds.
    private var outdated: [(key: ABSEpisodeProgressKey, limit: Int64)] = []

    /// - Parameter fileURL: override for tests; defaults to App Support.
    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
    }

    // MARK: - Pure merge (unit-tested)

    /// Merges a new update into an existing queue, keeping ONE entry per
    /// `(libraryItemId, episodeId)` — the one with the newest `lastUpdate`. A
    /// stale update (older than what's already queued) is dropped so a
    /// late-arriving background flush can't rewind progress.
    ///
    /// Keying on the pair (not just `libraryItemId`) matters once podcasts are
    /// in the queue: two episodes of the same show share `libraryItemId` and
    /// must not collide into one entry. `episodeId == nil` (books) behaves
    /// exactly as before — same single-key dedup.
    public static func merge(_ existing: [ABSProgressUpdate], with update: ABSProgressUpdate) -> [ABSProgressUpdate] {
        var result = existing
        if let idx = result.firstIndex(where: {
            $0.libraryItemId == update.libraryItemId && $0.episodeId == update.episodeId
        }) {
            if update.lastUpdate >= result[idx].lastUpdate {
                result[idx] = update
            }
            return result
        }
        result.append(update)
        return result
    }

    // MARK: - Queue ops

    /// Delete All My Data.
    func deleteAll() {
        pending = []
        isLoaded = true
        persist()
    }

    /// Adds (or supersedes) a book's progress in the queue and persists it.
    public func enqueue(_ update: ABSProgressUpdate) {
        loadIfNeeded()
        pending = Self.merge(pending, with: update)
        persist()
    }

    /// Current pending updates (snapshot).
    public func snapshot() -> [ABSProgressUpdate] {
        loadIfNeeded()
        return pending
    }

    /// The queued offline `currentTime` for one book (or one episode of a show,
    /// when `episodeId` is given), or `nil` if nothing is pending for it. Used
    /// to seed a live OR offline resume so playback can't rewind to an older
    /// position (ymf.6) or start over at 0 when a flush hasn't landed yet.
    ///
    /// `episodeId` MUST be passed when looking up an episode — two episodes of
    /// the same show share `libraryItemId`, so a book-only lookup (`nil`)
    /// against a show id would match whichever episode happened to be queued,
    /// not necessarily the one being resumed (beads_mobilemusic-uxc kickback).
    /// Defaulting to `nil` keeps existing book call sites unchanged.
    public func pendingPosition(forBook id: String, episodeId: String? = nil) -> Double? {
        snapshot().first { $0.libraryItemId == id && $0.episodeId == episodeId }?.currentTime
    }

    /// The server has been told a newer place for `key`.
    /// While the file can't be read (locked since a restart) this is remembered: the server
    /// takes any place it is sent, so the older stored one must never be flushed after it.
    public func removeOutdated(_ key: ABSEpisodeProgressKey, before date: Date) {
        loadIfNeeded()
        let limit = Int64(date.timeIntervalSince1970 * 1000)
        if !isLoaded { outdated.append((key, limit)) }
        let count = pending.count
        pending.removeAll { Self.isOutdated($0, key, limit) }
        if pending.count != count { persist() }
    }

    private static func isOutdated(_ update: ABSProgressUpdate, _ key: ABSEpisodeProgressKey, _ limit: Int64) -> Bool {
        update.libraryItemId == key.libraryItemId && update.episodeId == key.episodeId && update.lastUpdate < limit
    }

    public var isEmpty: Bool { snapshot().isEmpty }

    /// Flushes the queue via the batch endpoint. On a 2xx the queue is cleared;
    /// otherwise it is kept for the next attempt. A network error also keeps the
    /// queue. Returns true when the flush succeeded (or there was nothing to send).
    @discardableResult
    public func flush(via api: AudiobookshelfAPI) async -> Bool {
        loadIfNeeded()
        // Sent now, a newer place would be gone when the older stored one can be read.
        guard isLoaded else { return false }
        guard !pending.isEmpty else { return true }
        let batch = pending
        do {
            let status = try await api.batchUpdateProgress(batch)
            guard (200...299).contains(status) else { return false }
            // Only clear the items we actually sent — anything enqueued during
            // the request is preserved.
            let sentIDs = Set(batch.map(\.libraryItemId))
            pending.removeAll { sentIDs.contains($0.libraryItemId) && batch.contains($0) }
            persist()
            return true
        } catch {
            return false
        }
    }

    // MARK: - Persistence

    private func persist() {
        guard isLoaded else { return }
        if pending.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(pending) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func loadIfNeeded() {
        guard !isLoaded else { return }
        var stored: [ABSProgressUpdate]?
        do {
            stored = try PersistenceService.stored(at: fileURL)
        } catch {
            guard StoredDataProblem(error) == .undecodable,
                  (try? PersistenceService.shared.copyDamagedFile(at: fileURL)) != nil else { return }
        }
        pending = pending.reduce(stored ?? []) { Self.merge($0, with: $1) }
        for (key, limit) in outdated { pending.removeAll { Self.isOutdated($0, key, limit) } }
        outdated = []
        isLoaded = true
        persist() // also replaces a damaged file, or it would be copied at every launch
    }

    private static func defaultFileURL() -> URL {
        let appSupport = StorageLocation.applicationSupport
        return appSupport
            .appendingPathComponent(Constants.appName, isDirectory: true)
            .appendingPathComponent("abs-progress-queue.json")
    }
}
