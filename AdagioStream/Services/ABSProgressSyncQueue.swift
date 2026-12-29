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
// and goes on from its own places only, see `isFor` (Android's rules).
//
// The server takes whatever place it is sent. So the queue remembers the newest place
// each account's server took (`sent`) and never queues or sends an older one after it.
// An old place without an owner that is older than that is marked in the file as not
// that server's (`notFor`), so it can't set it back later, also after a restart or once the
// account is removed and added again.
//
// The same user's places on one server count for each of their accounts there, so the newest
// one wins (Android's beads_adagio-e9h7). An edit of an account's address takes its places along
// (`accountEdited`, Android's beads_adagio-ousq / h0fp, beads_mobilemusic-piby).
//
// As on Android since beads_adagio-nvm4 (beads_mobilemusic-wt8l): a place goes when its server takes
// it, or when it is older than `expiresAfter` and can't be sent: no account here may take it, or its
// server answered 403, 404 or 410 for its item. The owner hash is salted (`ABSPlaceSalt`), and a file that stays
// unreadable is set aside, see `setAsideIfStuck`.

import Foundation
import UIKit

/// Persisted, deduped queue of offline audiobook progress updates.
public actor ABSProgressSyncQueue {

    public static let shared = ABSProgressSyncQueue()

    private let fileURL: URL
    private var pending: [ABSProgressUpdate] = []
    /// The stored updates are in `pending`. Until then nothing is saved: the file can't be read
    /// only before the first unlock, when no account can be read either, so nothing is queued.
    private var isLoaded = false
    /// The newest place each account's server took, by account, item and episode. In memory:
    /// a sync that is still running ends with the app; `notFor` keeps what outlives it.
    private var sent: [String: Sent] = [:]
    /// Every position this app queued this run, by account, item and episode: every live sync is queued
    /// first, so the server's progress at one of them is this app's, however late it landed, not another
    /// device's (Android's `ownPlaces`, beads_adagio-kpl5 / buy2, beads_mobilemusic-nr6o).
    /// ponytail: one number per sync of an item, held for the run; cap it if runs ever last weeks of syncing.
    /// With whether it was finished: a finished server place is this app's only if this app sent it finished
    /// (Android's beads_adagio-4jo7).
    private var ownPlaces: [String: Set<OwnPlace>] = [:]
    private struct OwnPlace: Hashable {
        let time: Double
        let finished: Bool
        init(_ place: ABSProgressUpdate) { (time, finished) = (place.currentTime, place.isFinished) }
    }
    /// The last flush: the next one waits for it, or both would send the same places.
    private var flushing: Task<Bool, Never>?
    /// How many flushes were asked for. For tests.
    private(set) var flushRequests = 0
    /// Places made before this (Unix millis) are refused: a sync still running at a Delete All.
    /// ponytail: wall clock, like `lastUpdate`; a clock set back past a Delete All refuses places
    /// until it catches up or the app restarts (beads_mobilemusic-g7bq, point 4).
    private var deletedAt = Int64.min
    private let accounts: @Sendable () async -> [ABSAccount]
    /// Address edits since the app started, by account: playback that started before one still
    /// has the account as it was, and its places go to the new address (Android's `current`).
    /// In memory: that playback ends with the app.
    private var edits: [String: Edit] = [:]
    private let now: @Sendable () -> Date
    private let isUnlocked: @Sendable () async -> Bool
    /// Items each server, by account, has this run (`send`), and when one was last answered 404.
    private var itemsThere: Set<String> = []
    private var itemsMissing: [String: Date] = [:]
    /// Since when the file can't be read while unlocked, see `setAsideIfStuck`.
    private var unreadableSince: Date?
    private var setAsideFailed = false

    /// A place that can't be sent goes once it is this old (Android's `EXPIRES_AFTER`).
    static let expiresAfter: TimeInterval = 90 * 24 * 60 * 60
    /// How long a server's 404 for an item holds before it is asked again.
    static let askAgainAfter: TimeInterval = 60 * 60
    /// How long the file stays unreadable before it is set aside.
    static let setAsideAfter: TimeInterval = 10 * 60

    private struct Edit {
        /// The addresses it had, as `ABSPlaceOwner.server`.
        var servers: Set<String>
        let user: String
        var now: ABSPlaceOwner
    }

    /// A place `owner`'s server took: older ones that are theirs must not be queued or sent after it.
    private struct Sent {
        let libraryItemId: String
        let episodeId: String?
        let owner: ABSPlaceOwner
        let limit: Int64
    }

    /// - Parameters:
    ///   - fileURL: override for tests; defaults to App Support.
    ///   - accounts: the Audiobookshelf accounts on the phone.
    ///   - isUnlocked: whether the device's protected files can be read.
    init(fileURL: URL? = nil, accounts: (@Sendable () async -> [ABSAccount])? = nil,
         now: @escaping @Sendable () -> Date = Date.init, isUnlocked: (@Sendable () async -> Bool)? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        self.accounts = accounts ?? { await ProviderManager.shared.bookAccounts() }
        self.now = now
        self.isUnlocked = isUnlocked ?? { await MainActor.run { UIApplication.shared.isProtectedDataAvailable } }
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

    /// Delete All My Data. False when the file is still there (parity-nhb).
    @discardableResult
    func deleteAll() -> Bool {
        pending = []
        sent = [:]
        ownPlaces = [:]
        itemsThere = []
        itemsMissing = [:]
        ABSPlaceSalt.forget()
        deletedAt = Int64(Date().timeIntervalSince1970 * 1000)
        isLoaded = true
        persist()
        return !FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// Adds (or supersedes) a book's progress, played with `api`'s account, and persists it.
    /// Refused when it is older than what the server took, or made before a Delete All.
    public func enqueue(_ update: ABSProgressUpdate, via api: AudiobookshelfAPI) async {
        let owner = current(await api.placeOwner())
        // Before the hash: one made before a Delete All would store a new salt (beads_mobilemusic-pzaz).
        guard update.lastUpdate >= deletedAt else { return }
        var owned = update
        owned.account = owner.account
        owned.owner = owner.key(for: update.libraryItemId)
        loadIfNeeded()
        ownPlaces[Self.ownKey(owner.account, update), default: []].insert(OwnPlace(update))
        guard !isOutdated(owned, []) else { return }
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
        await pendingPlace(forBook: id, episodeId: episodeId, via: api)?.currentTime
    }

    /// `pendingPosition`'s queued place whole, with its `lastUpdate` (parity-txt).
    public func pendingPlace(forBook id: String, episodeId: String? = nil, via api: AudiobookshelfAPI) async -> ABSProgressUpdate? {
        let owner = current(await api.placeOwner())
        let accounts = await accounts()
        settle(accounts)
        return snapshot().filter { $0.libraryItemId == id && $0.episodeId == episodeId && Self.isFor($0, owner, accounts: accounts) }
            .max { $0.lastUpdate < $1.lastUpdate }
    }

    /// `api`'s server has been told a newer place for `key`, sent at `date`: older ones of its
    /// account are dropped, and refused from now on.
    public func removeOutdated(_ key: ABSEpisodeProgressKey, before date: Date, via api: AudiobookshelfAPI) async {
        let owner = current(await api.placeOwner())
        let accounts = await accounts()
        loadIfNeeded()
        noteSent(Sent(libraryItemId: key.libraryItemId, episodeId: key.episodeId, owner: owner,
                      limit: Int64(date.timeIntervalSince1970 * 1000)))
        settle(accounts)
    }

    /// The key of `ownPlaces`: an address edit keeps the account.
    private static func ownKey(_ account: String, _ place: ABSProgressUpdate) -> String {
        "\(account) \(place.libraryItemId) \(place.episodeId ?? "")"
    }

    /// `owner` as stored now: the account after an address edit while it is the same user.
    private func current(_ owner: ABSPlaceOwner) -> ABSPlaceOwner {
        guard let edit = edits[owner.account], edit.servers.contains(owner.server), owner.users.first == edit.user else { return owner }
        return edit.now
    }

    /// By account, server and user: an edit keeps the account and changes the server or the user. The same user's
    /// other account's limits count as well, see `isOutdated`.
    private func noteSent(_ place: Sent) {
        // And by user: an edit to another user keeps both, and the last user's limit still counts (beads_mobilemusic-fj7w).
        let key = "\(place.owner.account) \(place.owner.server) \(place.owner.users.first ?? "") \(place.libraryItemId) \(place.episodeId ?? "")"
        if place.limit > sent[key]?.limit ?? .min { sent[key] = place }
    }

    /// The server of an account it is for has a newer place. With no `accounts` known, only
    /// its own account's server counts.
    private func isOutdated(_ update: ABSProgressUpdate, _ accounts: [ABSAccount]) -> Bool {
        sent.values.contains {
            $0.libraryItemId == update.libraryItemId && $0.episodeId == update.episodeId && update.lastUpdate < $0.limit
                && Self.isFor(update, $0.owner, accounts: accounts)
        }
    }

    /// Drops the places a server has newer ones for, and marks an old place without an owner as
    /// not for each server that has a newer one (Android's `notFor`): if it ever turns out it
    /// could only be theirs, it must not set them back.
    private func settle(_ accounts: [ABSAccount]) {
        loadIfNeeded()
        rekey(for: accounts.compactMap(\.owner), accounts)
        let before = pending
        pending = pending.compactMap { update in
            guard !isOutdated(update, accounts) else { return nil }
            guard update.account == nil else { return update }
            var marked = update
            // Marks by account ID, as build 287 wrote them, become the server's while the account is there.
            var marks = update.notFor?.map { id in accounts.first { $0.id == id }?.mark(for: update.libraryItemId) ?? id }
            for place in sent.values where place.libraryItemId == update.libraryItemId && place.episodeId == update.episodeId
                && update.lastUpdate < place.limit {
                marks = (marks ?? []) + [place.owner.mark(for: update.libraryItemId)]
            }
            var seen = Set<String>()
            marked.notFor = marks?.filter { seen.insert($0).inserted }  // each once, in the order they came
            return marked
        }
        if pending != before { persist() }
    }

    /// Whether `update` is `owner`'s account's to send or go on from (Android's `isFor`):
    ///  - the same account's, unless it is now another user;
    ///  - the same user's on that server, known by the user ID, from another account of theirs, also
    ///    one that is gone (added again, or a new phone): the newest is theirs on either (Android's
    ///    beads_adagio-e9h7). Not by name: another server with the same key may have that name;
    ///  - one from a version before 287, which names neither, while no other account is on the same
    ///    host, which may be the same server, and that server had no newer one (`notFor`). Android
    ///    holds it the same way: a 404 from the other server is no proof that it isn't theirs.
    ///    ponytail: compares host names, so two people on one server under two names aren't told apart.
    static func isFor(_ update: ABSProgressUpdate, _ owner: ABSPlaceOwner, accounts: [ABSAccount]) -> Bool {
        let users = owner.keys(for: update.libraryItemId)
        if update.account == owner.account { return update.owner.map { users.isEmpty || users.contains($0) } ?? true }
        guard let mine = accounts.first(where: { $0.id == owner.account }) else { return false }
        if update.account != nil { return update.owner.map(owner.idKeys(for: update.libraryItemId).contains) ?? false }
        let marks = update.notFor ?? []
        return !marks.contains(owner.account) && Set(marks).isDisjoint(with: owner.marks(for: update.libraryItemId))
            && !accounts.contains { $0.id != mine.id && $0.host == mine.host }
    }

    public var isEmpty: Bool { snapshot().isEmpty }

    /// `before` was edited to `after`, the same account (Android's `accountEdited`, beads_adagio-ousq).
    /// While it is the same user, its places go along to the new address, or they would wait for
    /// the old one forever. So do the same user's places from an account that is gone; another
    /// account still on the old address keeps its own. Another user doesn't get them. What the old
    /// server took still stops older places, and an old place held back from it stays held back.
    /// Call once the edit is stored. No user known: they are held for the account's ID, which stays.
    /// ponytail: places in a file that can't be read yet (before the first unlock) stay with the old
    /// address, as on Android; an edit needs the phone unlocked, so that file is read by then.
    func accountEdited(from before: ABSPlaceOwner, to after: ABSPlaceOwner) async {
        guard before.account == after.account, let user = before.users.first, user == after.users.first else { return }
        let accounts = await accounts()
        loadIfNeeded()
        var edit = edits[after.account].flatMap { $0.user == user ? $0 : nil } ?? Edit(servers: [], user: user, now: after)
        edit.servers.insert(before.server)
        edit.now = after
        edits[after.account] = edit
        // Copied, not moved: another account of the user may still be on the old address.
        for place in sent.values where place.owner.server == before.server && place.owner.users.first == user {
            noteSent(Sent(libraryItemId: place.libraryItemId, episodeId: place.episodeId, owner: after, limit: place.limit))
        }
        let moved = pending.map { place in
            var place = place
            let item = place.libraryItemId
            if let key = place.owner, let account = place.account {
                let theirs = account == after.account ? before.keys(for: item)
                    : accounts.contains { $0.id == account } ? [] : before.idKeys(for: item)
                guard theirs.contains(key) else { return place }
                place.account = after.account
                place.owner = after.key(for: item)
            } else if place.account == nil, let marks = place.notFor, !Set(marks).isDisjoint(with: before.marks(for: item)),
                      !marks.contains(after.mark(for: item)) {
                place.notFor = marks + [after.mark(for: item)]
            }
            return place
        }
        if moved != pending {
            pending = moved
            persist()
        }
    }

    /// Flushes the queue via the batch endpoint. On a 2xx the queue is cleared;
    /// otherwise it is kept for the next attempt. A network error also keeps the
    /// queue. Returns true when the flush succeeded (or there was nothing to send).
    /// Only `api`'s account's places are sent, see `isFor`, one flush at a time.
    @discardableResult
    public func flush(via api: AudiobookshelfAPI) async -> Bool {
        // The Delete All marker as the flush is asked for: one waiting behind another must not start after it.
        let last = flushing, run = deletedAt
        flushRequests += 1
        let next = Task { _ = await last?.value; return await send(via: api, run: run) }
        flushing = next
        return await next.value
    }

    /// The accounts with places queued, each flushed when the app moves to the background (parity-nwl).
    func queuedAccounts() -> Set<String> {
        loadIfNeeded()
        return Set(pending.compactMap(\.account))
    }

    /// `run`: the Delete All marker when the flush was asked for. A Delete All since ends it: hashing a
    /// place would store a new salt (beads_mobilemusic-pzaz).
    private func send(via api: AudiobookshelfAPI, run: Int64) async -> Bool {
        let owner = await api.placeOwner()
        let accounts = await accounts()
        loadIfNeeded()
        if !isLoaded, await setAsideIfStuck() { loadIfNeeded() }
        // Sent now, a newer place would be gone when the older stored one can be read.
        guard isLoaded, deletedAt == run else { return false }
        // Nothing to hash: after a Delete All a hash would store a new salt (PR #101 review).
        guard !pending.isEmpty else { return true }
        // Without the salt the account's places would not be told from those of the user it had before.
        guard owner.users.isEmpty || owner.server.isEmpty || ABSPlaceSalt.value() != nil else { return false }
        settle(accounts)
        rekey(for: [owner], accounts)
        // Nothing goes without the salt: whose a place is can't be told then.
        let salted = ABSPlaceSalt.value() != nil
        // Old ones no account here may take go. Not before the accounts are read: then none would seem to.
        let kept = accounts.isEmpty || !salted ? pending : pending.filter { !isExpired($0) || Self.isTaken($0, by: accounts) }
        if kept != pending {
            pending = kept
            persist()
        }
        var mine = pending.filter { Self.isFor($0, owner, accounts: accounts) }
        // Only places for items the server has, also the account's own (Android's send, beads_mobilemusic-jkfw):
        // the batch request is answered with 200 also for an item the server doesn't have, or no longer lets
        // this user open. Held, the place goes if access comes back, or once it expires.
        var there: Set<String> = [], missing: Set<String> = []
        let asked = { (item: String) in "\(owner.account) \(owner.server) \(item)" }
        for item in Set(mine.map(\.libraryItemId)) {
            if itemsThere.contains(asked(item)) {
                there.insert(item)
            } else if itemsMissing[asked(item)].map({ now().timeIntervalSince($0) < Self.askAgainAfter }) != true {
                do {
                    if try await api.hasItem(id: item) {
                        there.insert(item)
                        itemsThere.insert(asked(item))
                        itemsMissing[asked(item)] = nil
                    } else {
                        missing.insert(item)
                        itemsMissing[asked(item)] = now()
                    }
                } catch {
                    for item in missing { itemsMissing[asked(item)] = nil }  // may be the same trouble
                    return false
                }
            }
        }
        // A wrong address or a proxy answers 404 for everything: then no 404 is believed, now or later.
        if !missing.isEmpty, there.isEmpty, !(await api.knowsUser()) {
            for item in missing { itemsMissing[asked(item)] = nil }
            missing = []
        }
        guard deletedAt == run else { return false }
        // An old place for an item its server no longer has can never be sent, unless another account may take it.
        let gone = !salted ? [] : mine.filter { missing.contains($0.libraryItemId) && isExpired($0)
            && !Self.isTaken($0, by: accounts, but: owner.account) }
        if !gone.isEmpty {
            pending.removeAll(where: gone.contains)
            persist()
        }
        mine.removeAll { !there.contains($0.libraryItemId) }
        guard !mine.isEmpty else { return true }
        // One per item and episode, the newest: an old one without an owner may be there too.
        let batch = Dictionary(grouping: mine) { ABSEpisodeProgressKey(libraryItemId: $0.libraryItemId, episodeId: $0.episodeId) }
            .values.compactMap { $0.max { $0.lastUpdate < $1.lastUpdate } }
        do {
            // A place the server has newer progress for, from another device, is dropped, not sent (Android's
            // beads_adagio-u5bp, beads_mobilemusic-7vac). Also one queued in this run: an app can stay suspended
            // for days (parity-4vw, beads_mobilemusic-nr6o). A session sync is stamped with the server's clock, so
            // this app's own older one landing late looks newer (kpl5): one at a position this app queued this run
            // doesn't count, see `ownPlaces`. A finish counts as this app's only if this app sent that place finished:
            // marked finished elsewhere (the web), the server keeps this app's position, and an older place would
            // undo it (beads_mobilemusic-tykh, parity-85g, Android's `newerThan`). A failed check stops the flush:
            // every place is kept.
            var newest: [ABSProgressUpdate] = []
            for place in batch {
                let key = ABSEpisodeProgressKey(libraryItemId: place.libraryItemId, episodeId: place.episodeId)
                if let there = try await api.progress(for: key), there.lastUpdate ?? 0 > place.lastUpdate,
                   ownPlaces[Self.ownKey(owner.account, place)]?.contains(where: {
                       $0.time == there.currentTime && ($0.finished || there.isFinished != true)
                   }) != true {
                    continue
                }
                newest.append(place)
            }
            // A Delete All during the checks: nothing more is sent.
            guard deletedAt == run else { return false }
            // A newer place the server took during the checks, from a live sync: an older one must not set it back.
            newest.removeAll { isOutdated($0, accounts) }
            // Sent now, the server's progress at them is this app's, also when the answer is lost (Android's `sending`).
            for place in newest { ownPlaces[Self.ownKey(owner.account, place), default: []].insert(OwnPlace(place)) }
            let status = newest.isEmpty ? 200 : try await api.batchUpdateProgress(newest)
            // A Delete All during the request: nothing of it is kept.
            guard deletedAt == run, (200...299).contains(status) else { return false }
            if newest.count < batch.count {
                DebugLogger.shared.log("Audiobook places: \(batch.count - newest.count) dropped, the server has newer progress",
                                       category: .player)
            }
            // Only clear the items we actually sent — anything enqueued during
            // the request is preserved. Also under the account as it is now, and whoever owns them
            // by now: its address may have been edited meanwhile (Android's h0fp). Those the server has
            // newer ones for go too.
            for place in newest {
                for owner in [owner, current(owner)] {
                    noteSent(Sent(libraryItemId: place.libraryItemId, episodeId: place.episodeId, owner: owner, limit: place.lastUpdate))
                }
            }
            pending.removeAll { place in mine.contains { $0.isSamePlace(as: place) } }
            persist()
            settle(accounts)
            return true
        } catch {
            return false
        }
    }

    /// Older than `expiresAfter` (Android's `expired`).
    private func isExpired(_ place: ABSProgressUpdate) -> Bool {
        place.lastUpdate < Int64((now().timeIntervalSince1970 - Self.expiresAfter) * 1000)
    }

    /// Whether an account here other than `but` may take `place` (Android's `takenByAnother`). One whose
    /// user isn't known (no sign-in stored) may: it can't be told.
    private static func isTaken(_ place: ABSProgressUpdate, by accounts: [ABSAccount], but: String? = nil) -> Bool {
        accounts.contains { account in
            guard account.id != but else { return false }
            guard let owner = account.owner, owner.users.first?.hasPrefix("id ") == true else { return true }
            return isFor(place, owner, accounts: accounts)
        }
    }

    /// A place stored with the plain hash of builds before 332 gets the salted one of whichever of `owners`
    /// it is (Android's `rekey`): then the file holds no hash a list of names could be tested against.
    /// One no account here takes keeps its hash, held for no one, until it expires.
    private func rekey(for owners: [ABSPlaceOwner], _ accounts: [ABSAccount]) {
        let rekeyed = pending.map { place in
            guard let key = place.owner,
                  let owner = owners.first(where: { $0.plainKeys(for: place.libraryItemId).contains(key) && Self.isFor(place, $0, accounts: accounts) }),
                  let salted = owner.key(for: place.libraryItemId) else { return place }
            var place = place
            place.owner = salted
            return place
        }
        if rekeyed != pending {
            pending = rekeyed
            persist()
        }
    }

    /// A file that stays unreadable while the device is unlocked is set aside after `setAsideAfter`
    /// (Android's nvm4): for good it would stop every flush. Its places stay in it, not sent; those
    /// queued since go on. Locked time doesn't count: then the file is only protected. True when moved.
    /// ponytail: counted from the first failed flush in this run; a shorter run never sets it aside.
    private func setAsideIfStuck() async -> Bool {
        guard await isUnlocked() else {
            unreadableSince = nil
            return false
        }
        let since = unreadableSince ?? now()
        unreadableSince = since
        guard !isLoaded, now().timeIntervalSince(since) >= Self.setAsideAfter else { return false }
        do {
            try PersistenceService.shared.setAsideFile(at: fileURL)
        } catch {
            if !setAsideFailed {  // once: it is tried at every flush
                let code = (error as NSError).code
                DebugLogger.shared.log("Audiobook places: the unreadable queue file could not be set aside (\(code))", category: .player)
            }
            setAsideFailed = true
            return false
        }
        setAsideFailed = false
        DebugLogger.shared.log("Audiobook places: the unreadable queue file was set aside; \(pending.count) places queued since are kept",
                               category: .player)
        return true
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

    /// A file that can't be read for the moment (before the first unlock) is read again at the next
    /// use; until then places are kept in memory and nothing is written over it. A damaged one is
    /// copied aside if it can be, and then replaced: a failed copy must not keep places from the file.
    private func loadIfNeeded() {
        guard !isLoaded else { return }
        var stored: [ABSProgressUpdate]?
        do {
            stored = try PersistenceService.stored(at: fileURL)
        } catch {
            guard StoredDataProblem(error) == .undecodable else { return }
            try? PersistenceService.shared.copyDamagedFile(at: fileURL)
        }
        pending = pending.reduce(stored ?? []) { Self.merge($0, with: $1) }
        isLoaded = true
        settle([]) // also replaces a damaged file, or it would be copied at every launch
        persist()
    }

    private static func defaultFileURL() -> URL {
        let appSupport = StorageLocation.applicationSupport
        return appSupport
            .appendingPathComponent(Constants.appName, isDirectory: true)
            .appendingPathComponent("abs-progress-queue.json")
    }
}

private extension ABSProgressUpdate {
    /// The same place, whoever owns it by now (Android's `send`): an edit may have moved it.
    func isSamePlace(as other: ABSProgressUpdate) -> Bool { runKey == other.runKey }

    /// The place, whoever owns it: the same for the same place, see `isSamePlace`.
    var runKey: String { "\(libraryItemId) \(episodeId ?? "") \(currentTime) \(isFinished) \(lastUpdate)" }
}

/// An Audiobookshelf account on the phone: its ID and host name, for whose places it may take.
struct ABSAccount: Sendable {
    let id: String
    /// Only the host name: a wider match only keeps old places waiting (Android's `host()`).
    let host: String
    /// Host, port and path, see `ABSPlaceOwner.server`.
    let server: String

    /// Whose places it takes; nil when that isn't known.
    var owner: ABSPlaceOwner? = nil

    init(id: String, host: URL, owner: ABSPlaceOwner? = nil) {
        self.id = id
        self.owner = owner
        self.host = (host.host?.lowercased() ?? "").replacingOccurrences(of: "\\.+$", with: "", options: .regularExpression)
        server = ABSPlaceOwner.server(host)
    }

    func mark(for item: String) -> String { ABSPlaceOwner(account: id, server: server, users: []).mark(for: item) }
}
