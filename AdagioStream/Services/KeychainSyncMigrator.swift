import Foundation
import Security
import os.log

/// Migrates existing Keychain items (saved before 9nl.1) from the legacy
/// attribute set (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`,
/// `kSecAttrSynchronizable = false`) to the new iCloud-Keychain-syncable
/// attribute set (`kSecAttrAccessibleAfterFirstUnlock`,
/// `kSecAttrSynchronizable = true`).
///
/// Idempotency:
/// - A `UserDefaults` flag (`keychainSyncMigrationCompleted`) gates the
///   migration so it runs at most once successfully across app launches.
/// - Even if the flag is somehow not set, re-running the migration over
///   already-migrated items is a benign no-op (the scan returns zero
///   legacy items).
///
/// Failure semantics (non-fatal):
/// - If migration fails for any item, the original entry remains readable.
/// - The completion flag is NOT set on partial failures, so the next
///   launch retries.
/// - The app continues launching with whatever credentials are readable.
///
/// Atomicity strategy (per 9nl.2 description):
/// - First attempt: `SecItemUpdate` to change attributes in place. Atomic;
///   no data-loss window.
/// - Fallback: read the data, attempt an add of a new synchronizable item,
///   and only on successful add delete the legacy item. This ordering means
///   any failure leaves the legacy item readable.
/// - Another device may have synced its item first: this device's accounts are
///   then added to it. A synchronizable item is never deleted.
/// - Real-device verification (whether `SecItemUpdate` actually propagates
///   the access-class transition to iCloud) is gated on bead 9nl.3 — a PO
///   action.
///
/// Observability:
/// - Per-item outcomes go to `os_log` under `com.adagiostream.app.migration`
///   so they surface in sysdiagnose.
/// - Counters are written to `MigrationDiagnostics` (UserDefaults-backed)
///   for the in-app Diagnostics screen.
@MainActor
public enum KeychainSyncMigrator {
    private static let log = OSLog(subsystem: "com.adagiostream.app.migration", category: "keychain-sync")
    private static let service = KeychainService.productionService

    /// Known account names that the app stores under the shared service.
    /// The migrator scans only these accounts; any item the app does not
    /// own remains untouched.
    private static let knownAccounts: [String] = [
        Constants.StorageKeys.providers
    ]

    /// Convenience entry point for production callers — uses
    /// `MigrationDiagnostics.shared`. Avoids the Swift 6 ban on referencing
    /// main-actor-isolated singletons in default-parameter values.
    public static func runIfNeeded() {
        runIfNeeded(diagnostics: .shared)
    }

    /// Runs the migration if it has not already completed.
    /// Safe to call from `ProviderManager.init` before any Keychain read.
    /// Tests may pass an isolated `MigrationDiagnostics` instance backed by
    /// a non-`.standard` `UserDefaults`.
    public static func runIfNeeded(
        diagnostics: MigrationDiagnostics
    ) {
        // Never on a test run: it would mark the user's own migration as done.
        guard !StorageLocation.isTestRun else { return }
        moveTokensToThisDevice()
        migrate(diagnostics: diagnostics, keychain: Keychain())
    }

    /// The Security calls, so that tests never touch a Keychain.
    struct Keychain {
        var copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching
        var update: (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate
        var add: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd
        var delete: (CFDictionary) -> OSStatus = SecItemDelete
    }

    static func migrate(diagnostics: MigrationDiagnostics, keychain: Keychain) {
        guard !diagnostics.migrationCompleted else {
            os_log("Migration already completed — skipping", log: log, type: .info)
            return
        }

        guard let candidates = scanLegacyItems(keychain) else {
            // Not the same as "nothing there": leave it for the next launch or unlock.
            diagnostics.recordRunStart(itemsFound: 0)
            diagnostics.recordFailed("stored items could not be read")
            os_log("Keychain could not be read; trying again later", log: log, type: .error)
            return
        }
        diagnostics.recordRunStart(itemsFound: candidates.count)

        if candidates.isEmpty {
            // Nothing to do — fresh install, or already migrated by a prior
            // run that didn't get to set the flag. Mark complete so we
            // short-circuit on subsequent launches.
            diagnostics.markMigrationCompleted()
            os_log("No legacy items found; marking migration complete", log: log, type: .info)
            return
        }

        var allSucceeded = true
        for account in candidates {
            let outcome = migrate(account: account, keychain)
            switch outcome {
            case .migrated:
                diagnostics.recordMigrated()
                os_log("Migrated account %{public}@", log: log, type: .info, account)
            case .skipped(let reason):
                diagnostics.recordSkipped()
                os_log("Skipped account %{public}@: %{public}@", log: log, type: .info, account, reason)
            case .failed(let reason):
                allSucceeded = false
                diagnostics.recordFailed("\(account): \(reason)")
                os_log("Failed to migrate account %{public}@: %{public}@",
                       log: log, type: .error, account, reason)
            }
        }

        if allSucceeded {
            diagnostics.markMigrationCompleted()
        }
    }

    /// beads_mobilemusic-9per: Audiobookshelf sign-in tokens are kept on this device only.
    /// Each synced token item is copied to one on this device only, and then deleted. Runs on
    /// every launch (and unlock), so whatever fails now is tried again; it never deletes a
    /// token before its copy is stored. When this device already has its own and the synced
    /// one differs, that is another device's, on an older version: left alone.
    static func moveTokensToThisDevice(_ keychain: Keychain = Keychain()) {
        let list: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var found: AnyObject?
        // Not found: nothing to move. Anything else (locked): the next launch or unlock.
        guard keychain.copyMatching(list as CFDictionary, &found) == errSecSuccess,
              let items = found as? [[String: Any]] else { return }
        let keys = items.compactMap { $0[kSecAttrAccount as String] as? String }
            .filter { $0.hasPrefix(AudiobookshelfAuth.tokenKeyPrefix) }
        for account in keys {
            let synced: Data, local: Data?
            do {
                guard let data = try read(account: account, synced: true, keychain) else { continue }
                synced = data
                local = try read(account: account, synced: false, keychain)
            } catch {
                continue
            }
            if local == nil {
                var item = query(account, synced: false)
                item[kSecValueData as String] = synced
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                guard keychain.add(item as CFDictionary, nil) == errSecSuccess else {
                    os_log("Tokens of %{public}@ stay synced until the next launch", log: log, type: .error, account)
                    continue
                }
            } else if local != synced {
                continue
            }
            _ = keychain.delete(query(account, synced: true) as CFDictionary)
            os_log("Tokens of %{public}@ moved to this device", log: log, type: .info, account)
        }
    }

    // MARK: - Internals

    private enum Outcome {
        case migrated
        case skipped(String)
        case failed(String)
    }

    /// Returns the subset of `knownAccounts` that have a legacy
    /// (non-synchronizable) Keychain entry. Nil when that can't be told, for example
    /// before the first unlock.
    private static func scanLegacyItems(_ keychain: Keychain) -> [String]? {
        var found: [String] = []
        for account in knownAccounts {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: false,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecReturnAttributes as String: true,
            ]
            var result: AnyObject?
            let status = keychain.copyMatching(query as CFDictionary, &result)
            switch status {
            case errSecSuccess: found.append(account)
            case errSecItemNotFound: break
            default: return nil
            }
        }
        return found
    }

    /// Migrates one account from legacy to synchronizable attributes.
    /// First attempts `SecItemUpdate` (atomic). That fails when another device already synced
    /// its item: then this device's accounts are added to that one, which is never deleted.
    /// The legacy entry goes only once its accounts are synced.
    private static func migrate(account: String, _ keychain: Keychain) -> Outcome {
        // Try in-place attribute update first.
        if updateInPlace(account: account, keychain) {
            return .migrated
        }

        let legacy: Data, synced: Data?
        do {
            guard let found = try read(account: account, synced: false, keychain) else {
                return .skipped("legacy item is gone")
            }
            legacy = found
            synced = try read(account: account, synced: true, keychain)
        } catch {
            return .failed("could not read the items")
        }

        if let synced {
            guard let merged = merge(legacy, into: synced) else { return .failed("could not merge the items") }
            guard merged == synced || keychain.update(
                query(account, synced: true) as CFDictionary, [kSecValueData as String: merged] as CFDictionary
            ) == errSecSuccess else { return .failed("update of synchronizable item failed") }
        } else {
            var item = query(account, synced: true)
            item[kSecValueData as String] = legacy
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            guard keychain.add(item as CFDictionary, nil) == errSecSuccess else {
                return .failed("add of synchronizable item failed")
            }
        }
        _ = keychain.delete(query(account, synced: false) as CFDictionary)
        return .migrated
    }

    /// The synced accounts, then those only this device has. Nil when one isn't a list of accounts.
    private static func merge(_ legacy: Data, into synced: Data) -> Data? {
        guard let old = try? JSONSerialization.jsonObject(with: legacy) as? [[String: Any]],
              let current = try? JSONSerialization.jsonObject(with: synced) as? [[String: Any]] else { return nil }
        let known = Set(current.compactMap { $0["id"] as? String })
        let missing = old.filter { !known.contains($0["id"] as? String ?? "") }
        return missing.isEmpty ? synced : try? JSONSerialization.data(withJSONObject: current + missing)
    }

    private static func query(_ account: String, synced: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synced,
        ]
    }

    private static func updateInPlace(account: String, _ keychain: Keychain) -> Bool {
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecAttrSynchronizable as String: kCFBooleanTrue as Any,
        ]
        return keychain.update(query(account, synced: false) as CFDictionary, attributes as CFDictionary) == errSecSuccess
    }

    /// Nil only when there is no such item.
    private static func read(account: String, synced: Bool, _ keychain: Keychain) throws -> Data? {
        var query = query(account, synced: synced)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: AnyObject?
        let status = keychain.copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainService.KeychainError.readFailed(status)
        }
        return data
    }
}
