import Foundation

/// The stored account list: a JSON array of accounts, which iCloud Keychain syncs between
/// devices. Each save merges with what is stored right then, so one device's list never
/// replaces another's changes (beads_mobilemusic-itzz).
///
/// The merge is three-way, by account ID. `base` is the list this device last read or saved:
/// - An account stored but not in `base` was added elsewhere (or this version can't read it): kept.
/// - An account in `base` but no longer stored was deleted elsewhere: it stays deleted, unless
///   it was changed here, which is refused with `deletedElsewhere`.
/// - An account in `base` but not in the local list was deleted here: removed.
/// - Of an account changed here, the top-level fields that differ from `base` replace the
///   stored ones; its other fields keep the stored values, with any edit made elsewhere.
/// - Nothing stored although something was read before: the Keychain may have dropped the item, which
///   can't be told from a Delete All on another device, so the user decides (parity-373). Refused
///   with `goneFromICloud`; with `keepIfGone` (they chose Keep) `base` and `unknown` count as
///   stored, so this device keeps its accounts, with its own changes. Keep never drops one of
///   this device's accounts, also when a list was stored meanwhile: they are all added to it.
/// Nothing new is stored, so older builds read the list as before.
/// The stored format must stay a JSON array for good: anything else is taken as damaged, which
/// start over with accounts only sets aside (parity-t68.67).
enum AccountList {
    enum SaveError: Error, Equatable {
        /// The stored list can't be read right now, for example before the first unlock.
        case unreadable
        /// What is stored is not a list of accounts. It is never saved over.
        case notAList
        /// An account changed here was deleted on another device meanwhile.
        case deletedElsewhere
        /// Nothing is stored although this device read accounts; see the type's comment.
        case goneFromICloud
    }

    /// The accounts this version knows, and the stored entries it doesn't, as they are.
    /// Nil when `data` is not a list.
    static func decode(_ data: Data) -> (known: [Provider], unknown: [Any])? {
        guard let stored = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return nil }
        var known: [Provider] = []
        var unknown: [Any] = []
        // One by one, so an account this version doesn't know leaves the others alone.
        for account in stored {
            if let json = try? JSONSerialization.data(withJSONObject: account, options: .fragmentsAllowed),
               let provider = try? JSONDecoder().decode(Provider.self, from: json) {
                known.append(provider)
            } else {
                unknown.append(account)
            }
        }
        return (known, unknown)
    }

    /// Reads what is stored, merges `local` into it and writes the result, which it returns.
    /// `unknown` are the entries this version couldn't decode at the last read or save.
    /// Throws a `SaveError`, and writes nothing, when the stored list can't be read or the
    /// merge is refused; a failed `write` throws its own error.
    @MainActor
    static func save(
        _ local: [Provider], base: [Provider], unknown: [Any], keepIfGone: Bool = false,
        read: @MainActor () async throws -> Data?, write: @MainActor (Data) throws -> Void
    ) async throws -> (known: [Provider], unknown: [Any]) {
        // ponytail: no lock between the read and the write. The Keychain read doesn't suspend,
        // so two saves of this device can't interleave; add a queue if it ever does.
        var stored: [Any] = []
        let current: Data?
        do { current = try await read() } catch { throw SaveError.unreadable }
        if let current {
            guard let list = try? JSONSerialization.jsonObject(with: current) as? [Any] else { throw SaveError.notAList }
            stored = list
        } else {
            guard keepIfGone || (base.isEmpty && unknown.isEmpty) else { throw SaveError.goneFromICloud }
            stored = try base.map(encoded) + unknown
        }
        // Keep: an account here missing from a list that came back meanwhile counts as added,
        // never as deleted elsewhere; one on both sides gets the usual three-way merge, so an
        // edit made elsewhere since stays (review of #136).
        let storedIDs = Set(stored.compactMap { (($0 as? [String: Any])?["id"] as? String).flatMap(UUID.init(uuidString:)) })
        let mergeBase = keepIfGone ? base.filter { storedIDs.contains($0.id) } : base
        let data = try JSONSerialization.data(withJSONObject: merge(local, base: mergeBase, stored: stored))
        try write(data)
        return decode(data) ?? ([], [])
    }

    /// See the type's comment for the rules.
    static func merge(_ local: [Provider], base: [Provider], stored: [Any]) throws -> [Any] {
        let before = Dictionary(base.map { ($0.id, $0) }) { first, _ in first }
        let mine = Dictionary(local.map { ($0.id, $0) }) { first, _ in first }
        var merged: [Any] = []
        var seen = Set<UUID>()
        for entry in stored {
            guard let fields = entry as? [String: Any],
                  let id = (fields["id"] as? String).flatMap(UUID.init(uuidString:)) else {
                merged.append(entry)
                continue
            }
            seen.insert(id)
            if let account = mine[id] {
                merged.append(account == before[id] ? entry : fields.merging(try changes(account, from: before[id])) { $1 })
            } else if before[id] == nil {
                merged.append(entry)
            }
        }
        for account in local where !seen.contains(account.id) {
            guard let old = before[account.id] else {
                merged.append(try encoded(account))
                continue
            }
            if account != old { throw SaveError.deletedElsewhere }
        }
        return merged
    }

    /// The top-level fields of `account` that differ from `old`; all of them without `old`.
    private static func changes(_ account: Provider, from old: Provider?) throws -> [String: Any] {
        let fields = try encoded(account)
        guard let old else { return fields }
        let before = try encoded(old)
        // NSObject equality takes `true` for 1, but both sides come from the same encoder,
        // so a field always has the same JSON type on each.
        return fields.filter { key, value in (value as? NSObject) != (before[key] as? NSObject) }
    }

    private static func encoded(_ account: Provider) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(account)) as? [String: Any] ?? [:]
    }
}
