import Foundation
import Security

/// Wrapper around the iOS Keychain for storing provider credentials.
///
/// Items are written with `kSecAttrAccessibleAfterFirstUnlock` and
/// `kSecAttrSynchronizable = true` so iCloud Keychain syncs them across the
/// user's Apple-ID-paired devices (including the tvOS app), except `deviceOnly` ones,
/// such as Audiobookshelf sign-in tokens (beads_mobilemusic-9per). Reads and
/// deletes use `kSecAttrSynchronizableAny` so the post-migration app sees
/// both legacy local-only items AND iCloud-synced items. Without `Any` on
/// the read side, the app silently misses iCloud-synced items and signs
/// the user out on a fresh install.
///
/// The service identifier (`com.adagiostream.app`) is byte-identical
/// across the iOS and tvOS apps, despite the tvOS bundle ID being
/// `com.adagiostream.tv`. iCloud Keychain matches on
/// service+account+access-group, not bundle ID. Tests may pass a unique
/// service id (e.g., `com.adagiostream.app.tests`) to the underscore-
/// prefixed `_*` overloads so they never touch production-keyed entries.
public enum KeychainService {
    /// The production service identifier. Locked byte-identical across
    /// platforms — renaming it orphans existing user data.
    public static let productionService = "com.adagiostream.app"

    /// The service the app uses. A test run gets its own, so tests can't replace
    /// or delete the user's accounts (beads_mobilemusic-m4bn).
    static let service = serviceName(isTestRun: StorageLocation.isTestRun)

    static func serviceName(isTestRun: Bool) -> String {
        isTestRun ? "com.adagiostream.app.tests.host" : productionService
    }

    /// Only the app's own items go to iCloud Keychain.
    static func syncs(service: String) -> Bool { service == productionService }

    /// Saves `data` under `key`, replacing any existing entry. Items are
    /// marked synchronizable so iCloud Keychain propagates them, unless `deviceOnly`:
    /// then it stays out of iCloud Keychain, and an encrypted backup restores it only to
    /// this same device.
    public static func save(_ data: Data, for key: String, deviceOnly: Bool = false) throws {
        try _save(data, for: key, service: service, deviceOnly: deviceOnly)
    }

    /// Loads the data stored under `key`, returning `nil` if no item
    /// exists or the read fails. Uses
    /// `kSecAttrSynchronizable = kSecAttrSynchronizableAny` so iCloud
    /// synced items written by another device are found alongside legacy
    /// local-only items.
    /// `deviceOnly`: only the item on this device only, never a synced one.
    public static func load(for key: String, deviceOnly: Bool = false) -> Data? {
        _load(for: key, service: service, deviceOnly: deviceOnly)
    }

    /// Like `load`, but throws when an item may exist and can't be read (for example
    /// before the first unlock), so the caller doesn't take it for "nothing stored".
    static func read(for key: String) throws -> Data? {
        try _read(for: key, service: service)
    }

    /// Deletes the item stored under `key`. Uses
    /// `kSecAttrSynchronizable = kSecAttrSynchronizableAny` so iCloud
    /// synced copies are also removed; otherwise delete operations would
    /// leave orphaned synced items.
    /// `deviceOnly`: only the item on this device only; a synced one stays.
    public static func delete(for key: String, deviceOnly: Bool = false) {
        _delete(for: key, service: service, deviceOnly: deviceOnly)
    }

    /// Deletes every item of the app (accounts and sign-in tokens), synced copies included.
    /// `delete` is a test seam.
    @discardableResult
    static func deleteAll(delete: (CFDictionary) -> OSStatus = SecItemDelete) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        let status = delete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - Service-parameterized variants (tests + migrator)

    /// Save under an arbitrary service id. Used by tests with a unique
    /// `com.adagiostream.app.tests` identifier.
    ///
    /// An existing item is changed in place and keeps its attributes, so a failed save
    /// leaves the stored data as it was. Never delete first: that loses every account when
    /// the add then fails. A `deviceOnly` save never changes a synced item. `update` and `add`
    /// are test seams.
    public static func _save(
        _ data: Data, for key: String, service: String, deviceOnly: Bool = false,
        update: (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate,
        add: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd
    ) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: synchronizable(deviceOnly),
        ]
        var status = update(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            let item: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: key,
                kSecValueData as String: data,
                kSecAttrAccessible as String: deviceOnly ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleAfterFirstUnlock,
                kSecAttrSynchronizable as String: !deviceOnly && syncs(service: service),
            ]
            status = add(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw KeychainError.saveFailed(status)
        }
    }

    /// Load under an arbitrary service id. See `_save`.
    public static func _load(for key: String, service: String, deviceOnly: Bool = false) -> Data? {
        (try? _read(for: key, service: service, deviceOnly: deviceOnly)) ?? nil
    }

    private static func _read(for key: String, service: String, deviceOnly: Bool = false) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: synchronizable(deviceOnly),
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.readFailed(status) }
        return result as? Data
    }

    /// Delete under an arbitrary service id. See `_save`.
    @discardableResult
    public static func _delete(for key: String, service: String, deviceOnly: Bool = false) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: synchronizable(deviceOnly),
        ]
        return SecItemDelete(query as CFDictionary)
    }

    /// What a query matches: the item on this device only, or that one and the synced one.
    private static func synchronizable(_ deviceOnly: Bool) -> Any {
        deviceOnly ? kCFBooleanFalse as Any : kSecAttrSynchronizableAny
    }

    /// parity-t68.67: of the items under `key`, the synced one and an older one on this device only
    /// (from before 9nl.1) apart, each whose data `isReadable` rejects is copied to an item nothing
    /// reads, on this device only, which Delete All My Data removes, and then removed by its exact
    /// attributes. Readable ones are never touched. Throws, leaving that item in place, when one
    /// can't be read or set aside: `PartlySetAside` when an earlier one already was.
    static func setAside(_ key: String, service: String = service, unless isReadable: (Data) -> Bool) throws {
        var setAsideOne = false
        for synced in [true, false] {
            do {
                let item: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: key,
                    kSecAttrSynchronizable as String: synced,
                ]
                var result: AnyObject?
                let found = SecItemCopyMatching(item.merging([
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecReturnData as String: true,
                ]) { $1 } as CFDictionary, &result)
                if found == errSecItemNotFound { continue }
                guard found == errSecSuccess, let data = result as? Data else { throw KeychainError.readFailed(found) }
                guard !isReadable(data) else { continue }
                let copy = "\(key).\(UUID().uuidString).unreadable"
                try _save(data, for: copy, service: service, deviceOnly: true)
                let deleted = SecItemDelete(item as CFDictionary)
                guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
                    _delete(for: copy, service: service)
                    throw KeychainError.deleteFailed(deleted)
                }
                setAsideOne = true
            } catch {
                throw setAsideOne ? PartlySetAside(underlying: error) : error
            }
        }
    }

    /// `setAside` set an item aside, each with its copy, before `underlying` stopped it.
    struct PartlySetAside: Error {
        let underlying: Error
    }

    public enum KeychainError: Error, LocalizedError {
        case saveFailed(OSStatus)
        case readFailed(OSStatus)
        case deleteFailed(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .saveFailed(let status):
                return "Keychain save failed (status \(status))"
            case .readFailed(let status):
                return "Keychain read failed (status \(status))"
            case .deleteFailed(let status):
                return "Keychain delete failed (status \(status))"
            }
        }
    }
}
