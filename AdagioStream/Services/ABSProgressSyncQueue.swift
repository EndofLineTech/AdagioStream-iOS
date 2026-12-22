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
//
// Each place carries its owner (beads_mobilemusic-jl5g): a hash of the item, the
// server and the user that played it. An account sends, removes and goes on from
// its own places only. One stored by an older version has no owner: it is the
// account's only while that is the one Audiobookshelf account on the phone. With
// more, it could be another person's, so it waits and goes to none of them.

import Foundation

/// Persisted, deduped queue of offline audiobook progress updates.
public actor ABSProgressSyncQueue {

    public static let shared = ABSProgressSyncQueue()

    private let fileURL: URL
    /// Takes what changes while `fileURL` can't be read (a start before the first unlock): it can
    /// be written then, so nothing is lost when iOS ends the app before the unlock. Item IDs,
    /// times and owner hashes only, no login.
    private var lockedURL: URL { fileURL.appendingPathExtension("locked") }
    private var pending: [ABSProgressUpdate] = []
    /// The stored updates are in `pending`. Until then (a locked device) they go to `lockedURL`.
    private var isLoaded = false
    private var isLockedFileRead = false
    /// `removeOutdated` calls made before the file could be read, applied to what it holds.
    private var outdated: [Outdated] = []
    private let accountCount: @Sendable () async -> Int

    /// A newer place the server has: older ones of these owners must not be sent after it.
    private struct Outdated: Codable {
        let libraryItemId: String
        let episodeId: String?
        let owners: [String]
        /// Also a place without an owner, which was this account's.
        let unowned: Bool
        let limit: Int64
    }

    private struct Locked: Codable {
        var pending: [ABSProgressUpdate]
        var outdated: [Outdated]
    }

    /// - Parameters:
    ///   - fileURL: override for tests; defaults to App Support.
    ///   - accountCount: the Audiobookshelf accounts on the phone, for places without an owner.
    public init(fileURL: URL? = nil, accountCount: (@Sendable () async -> Int)? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        self.accountCount = accountCount ?? {
            await MainActor.run {
                ProviderManager.shared.providers.filter { if case .audiobookshelf = $0.type { true } else { false } }.count
            }
        }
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
            $0.libraryItemId == update.libraryItemId && $0.episodeId == update.episodeId && $0.owner == update.owner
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
        outdated = []
        isLoaded = true
        isLockedFileRead = true
        persist()
    }

    /// Adds (or supersedes) a book's progress, played with `api`'s account, and persists it.
    public func enqueue(_ update: ABSProgressUpdate, via api: AudiobookshelfAPI) async {
        var owned = update
        owned.owner = await api.placeOwner().key(for: update.libraryItemId)
        loadIfNeeded()
        pending = Self.merge(pending, with: owned)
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
    public func pendingPosition(forBook id: String, episodeId: String? = nil, via api: AudiobookshelfAPI) async -> Double? {
        let isMine = await ownership(api)
        return snapshot().filter { $0.libraryItemId == id && $0.episodeId == episodeId && isMine($0) }
            .max { $0.lastUpdate < $1.lastUpdate }?.currentTime
    }

    /// `api`'s server has been told a newer place for `key`.
    /// While the file can't be read (locked since a restart) this is remembered: the server
    /// takes any place it is sent, so the older stored one must never be flushed after it.
    public func removeOutdated(_ key: ABSEpisodeProgressKey, before date: Date, via api: AudiobookshelfAPI) async {
        let owners = await api.placeOwner().keys(for: key.libraryItemId)
        let unowned = await accountCount() == 1
        loadIfNeeded()
        let record = Outdated(libraryItemId: key.libraryItemId, episodeId: key.episodeId, owners: owners,
                              unowned: unowned, limit: Int64(date.timeIntervalSince1970 * 1000))
        if !isLoaded { outdated.append(record) }
        let count = pending.count
        pending.removeAll { Self.isOutdated($0, record) }
        if pending.count != count || !isLoaded { persist() }
    }

    private static func isOutdated(_ update: ABSProgressUpdate, _ record: Outdated) -> Bool {
        update.libraryItemId == record.libraryItemId && update.episodeId == record.episodeId && update.lastUpdate < record.limit
            && (update.owner.map(record.owners.contains) ?? record.unowned)
    }

    /// Whether a place is `api`'s account's: its own, or one without an owner while it is the only account.
    private func ownership(_ api: AudiobookshelfAPI) async -> (ABSProgressUpdate) -> Bool {
        let owner = await api.placeOwner()
        let unowned = await accountCount() == 1
        return { update in update.owner.map { owner.keys(for: update.libraryItemId).contains($0) } ?? unowned }
    }

    public var isEmpty: Bool { snapshot().isEmpty }

    /// Flushes the queue via the batch endpoint. On a 2xx the queue is cleared;
    /// otherwise it is kept for the next attempt. A network error also keeps the
    /// queue. Returns true when the flush succeeded (or there was nothing to send).
    /// Only `api`'s account's places are sent, see `ownership`.
    @discardableResult
    public func flush(via api: AudiobookshelfAPI) async -> Bool {
        let isMine = await ownership(api)
        loadIfNeeded()
        // Sent now, a newer place would be gone when the older stored one can be read.
        guard isLoaded else { return false }
        let mine = pending.filter(isMine)
        guard !mine.isEmpty else { return true }
        // One per item and episode, the newest: an old one without an owner may be there too.
        let batch = Dictionary(grouping: mine) { ABSEpisodeProgressKey(libraryItemId: $0.libraryItemId, episodeId: $0.episodeId) }
            .values.compactMap { $0.max { $0.lastUpdate < $1.lastUpdate } }
        do {
            let status = try await api.batchUpdateProgress(batch)
            guard (200...299).contains(status) else { return false }
            // Only clear the items we actually sent — anything enqueued during
            // the request is preserved.
            pending.removeAll { mine.contains($0) }
            persist()
            return true
        } catch {
            return false
        }
    }

    // MARK: - Persistence

    private func persist() {
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard isLoaded else {
            guard let data = try? JSONEncoder().encode(Locked(pending: pending, outdated: outdated)) else { return }
            try? data.write(to: lockedURL, options: [.atomic, .noFileProtection])
            return
        }
        let isSaved: Bool
        if pending.isEmpty {
            isSaved = (try? FileManager.default.removeItem(at: fileURL)) != nil || !FileManager.default.fileExists(atPath: fileURL.path)
        } else {
            guard let data = try? JSONEncoder().encode(pending) else { return }
            isSaved = (try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
        }
        // Read again at the next start, it would only change what is newer.
        if isSaved { try? FileManager.default.removeItem(at: lockedURL) }
    }

    private func loadIfNeeded() {
        if !isLockedFileRead {
            isLockedFileRead = true
            if let locked: Locked = try? PersistenceService.stored(at: lockedURL) {
                pending = pending.reduce(locked.pending) { Self.merge($0, with: $1) }
                outdated = locked.outdated + outdated
            }
        }
        guard !isLoaded else { return }
        var stored: [ABSProgressUpdate]?
        do {
            stored = try PersistenceService.stored(at: fileURL)
        } catch {
            guard StoredDataProblem(error) == .undecodable,
                  (try? PersistenceService.shared.copyDamagedFile(at: fileURL)) != nil else { return }
        }
        pending = pending.reduce(stored ?? []) { Self.merge($0, with: $1) }
        for record in outdated { pending.removeAll { Self.isOutdated($0, record) } }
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
