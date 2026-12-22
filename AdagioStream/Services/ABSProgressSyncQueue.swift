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
// Each place carries its owner (beads_mobilemusic-jl5g): the account it was played
// with, and a hash of the item, the server and the user. An account sends, removes
// and goes on from its own places only, see `isFor`. One stored by an older version
// has neither: it is the account's only while that is the one Audiobookshelf account
// on the phone. With more, it could be another person's, so it waits and goes to none.
//
// The server takes whatever place it is sent. So the queue remembers the newest place
// each account's server took (`sent`) and never queues or sends an older one after it.

import Foundation

/// Persisted, deduped queue of offline audiobook progress updates.
public actor ABSProgressSyncQueue {

    public static let shared = ABSProgressSyncQueue()

    private let fileURL: URL
    private var pending: [ABSProgressUpdate] = []
    /// The stored updates are in `pending`. Until then nothing is saved: the file can't be read
    /// only before the first unlock, when no account can be read either, so nothing is queued.
    private var isLoaded = false
    /// The newest place each account's server took, by account, item and episode. In memory:
    /// a sync that is still running ends with the app.
    private var sent: [String: Sent] = [:]
    /// Places made before this (Unix millis) are refused: a sync still running at a Delete All.
    /// ponytail: wall clock, like `lastUpdate`; a clock set back past a Delete All refuses places
    /// until it catches up or the app restarts (beads_mobilemusic-g7bq, point 4).
    private var deletedAt = Int64.min
    private let accountCount: @Sendable () async -> Int

    /// A place `owner`'s server took: older ones that are theirs must not be queued or sent after it.
    private struct Sent {
        let libraryItemId: String
        let episodeId: String?
        let owner: ABSPlaceOwner
        /// The only Audiobookshelf account on the phone, so also a place without an owner.
        let isOnly: Bool
        let limit: Int64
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
            $0.libraryItemId == update.libraryItemId && $0.episodeId == update.episodeId
                && $0.account == update.account && $0.owner == update.owner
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
        sent = [:]
        deletedAt = Int64(Date().timeIntervalSince1970 * 1000)
        isLoaded = true
        persist()
    }

    /// Adds (or supersedes) a book's progress, played with `api`'s account, and persists it.
    /// Refused when it is older than what the server took, or made before a Delete All.
    public func enqueue(_ update: ABSProgressUpdate, via api: AudiobookshelfAPI) async {
        let owner = await api.placeOwner()
        var owned = update
        owned.account = owner.account
        owned.owner = owner.key(for: update.libraryItemId)
        loadIfNeeded()
        guard update.lastUpdate >= deletedAt, !isOutdated(owned) else { return }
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
        let owner = await api.placeOwner()
        let isOnly = await accountCount() == 1
        return snapshot().filter { $0.libraryItemId == id && $0.episodeId == episodeId && Self.isFor($0, owner, isOnly: isOnly) }
            .max { $0.lastUpdate < $1.lastUpdate }?.currentTime
    }

    /// `api`'s server has been told a newer place for `key`, sent at `date`: older ones of its
    /// account are dropped, and refused from now on.
    public func removeOutdated(_ key: ABSEpisodeProgressKey, before date: Date, via api: AudiobookshelfAPI) async {
        let owner = await api.placeOwner()
        let isOnly = await accountCount() == 1
        loadIfNeeded()
        noteSent(Sent(libraryItemId: key.libraryItemId, episodeId: key.episodeId, owner: owner, isOnly: isOnly,
                      limit: Int64(date.timeIntervalSince1970 * 1000)))
        let count = pending.count
        pending.removeAll(where: isOutdated)
        if pending.count != count { persist() }
    }

    private func noteSent(_ place: Sent) {
        let key = "\(place.owner.account) \(place.libraryItemId) \(place.episodeId ?? "")"
        if place.limit > sent[key]?.limit ?? .min { sent[key] = place }
    }

    /// The server of an account it is for has a newer place.
    private func isOutdated(_ update: ABSProgressUpdate) -> Bool {
        sent.values.contains {
            $0.libraryItemId == update.libraryItemId && $0.episodeId == update.episodeId && update.lastUpdate < $0.limit
                && Self.isFor(update, $0.owner, isOnly: $0.isOnly)
        }
    }

    /// Whether `update` is `owner`'s account's to send or go on from:
    ///  - the same account's, unless it is now another user;
    ///  - the same user's on the same server from another account (added again, or a new phone);
    ///  - one from a version before 287, which names neither, while `isOnly` (the only account).
    static func isFor(_ update: ABSProgressUpdate, _ owner: ABSPlaceOwner, isOnly: Bool) -> Bool {
        let users = owner.keys(for: update.libraryItemId)
        if update.account == owner.account { return update.owner.map { users.isEmpty || users.contains($0) } ?? true }
        if let user = update.owner { return users.contains(user) }
        return update.account == nil && isOnly
    }

    public var isEmpty: Bool { snapshot().isEmpty }

    /// Flushes the queue via the batch endpoint. On a 2xx the queue is cleared;
    /// otherwise it is kept for the next attempt. A network error also keeps the
    /// queue. Returns true when the flush succeeded (or there was nothing to send).
    /// Only `api`'s account's places are sent, see `isFor`.
    @discardableResult
    public func flush(via api: AudiobookshelfAPI) async -> Bool {
        let owner = await api.placeOwner()
        let isOnly = await accountCount() == 1
        loadIfNeeded()
        // Sent now, a newer place would be gone when the older stored one can be read.
        guard isLoaded else { return false }
        let mine = pending.filter { Self.isFor($0, owner, isOnly: isOnly) }
        guard !mine.isEmpty else { return true }
        // One per item and episode, the newest: an old one without an owner may be there too.
        let batch = Dictionary(grouping: mine) { ABSEpisodeProgressKey(libraryItemId: $0.libraryItemId, episodeId: $0.episodeId) }
            .values.compactMap { $0.max { $0.lastUpdate < $1.lastUpdate } }
        do {
            let status = try await api.batchUpdateProgress(batch)
            guard (200...299).contains(status) else { return false }
            // Only clear the items we actually sent — anything enqueued during
            // the request is preserved.
            for place in batch {
                noteSent(Sent(libraryItemId: place.libraryItemId, episodeId: place.episodeId, owner: owner, isOnly: isOnly,
                              limit: place.lastUpdate))
            }
            pending.removeAll { mine.contains($0) }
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
        pending.removeAll(where: isOutdated)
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
