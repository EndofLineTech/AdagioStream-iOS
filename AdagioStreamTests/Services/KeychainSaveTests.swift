import Security
import XCTest
@testable import AdagioStream

/// beads_mobilemusic-wx7o: a save that fails must leave the stored item as it was.
/// Uses stand-ins for the Security calls, never a Keychain.
final class KeychainSaveTests: XCTestCase {
    private var stored: Data?
    private var updateStatus: OSStatus = errSecSuccess
    private var addStatus: OSStatus = errSecSuccess
    private var updates: [[String: Any]] = []
    private var adds: [[String: Any]] = []

    private func save(_ text: String) throws {
        try KeychainService._save(
            Data(text.utf8), for: "key", service: KeychainService.productionService,
            update: { _, changes in
                let changes = changes as? [String: Any] ?? [:]
                self.updates.append(changes)
                guard self.stored != nil else { return errSecItemNotFound }
                guard self.updateStatus == errSecSuccess else { return self.updateStatus }
                self.stored = changes[kSecValueData as String] as? Data
                return errSecSuccess
            },
            add: { item, _ in
                let item = item as? [String: Any] ?? [:]
                self.adds.append(item)
                guard self.addStatus == errSecSuccess else { return self.addStatus }
                self.stored = item[kSecValueData as String] as? Data
                return errSecSuccess
            }
        )
    }

    func testAnExistingItemIsChangedInPlace() throws {
        stored = Data("old".utf8)
        try save("new")
        XCTAssertEqual(stored, Data("new".utf8))
        XCTAssertTrue(adds.isEmpty)
        // Only the data: the item keeps its accessibility and sync attributes.
        XCTAssertEqual(updates.map { Array($0.keys) }, [[kSecValueData as String]])
    }

    func testAFailedSaveKeepsTheStoredItem() {
        stored = Data("old".utf8)
        updateStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(try save("new"))
        XCTAssertEqual(stored, Data("old".utf8))
        XCTAssertTrue(adds.isEmpty)
    }

    func testAMissingItemIsAddedWithTheUsualAttributes() throws {
        try save("new")
        XCTAssertEqual(stored, Data("new".utf8))
        let item: [String: Any] = try XCTUnwrap(adds.first)
        let access = item[kSecAttrAccessible as String] as? String
        XCTAssertEqual(access, kSecAttrAccessibleAfterFirstUnlock as String)
        XCTAssertEqual(item[kSecAttrSynchronizable as String] as? Bool, true)
    }

    /// Delete All Data: also tokens, whose keys hold account IDs that may no longer be known.
    func testDeleteAllCoversEveryItemOfTheApp() {
        var queries: [[String: Any]] = []
        KeychainService.deleteAll { query in
            queries.append(query as? [String: Any] ?? [:])
            return errSecSuccess
        }
        XCTAssertEqual(queries.count, 1)
        XCTAssertEqual(queries.first?[kSecAttrService as String] as? String, KeychainService.service)
        XCTAssertNil(queries.first?[kSecAttrAccount as String])
        let synchronizable = queries.first?[kSecAttrSynchronizable as String] as? String
        XCTAssertEqual(synchronizable, kSecAttrSynchronizableAny as String)
    }

    /// Only "not found" means there is nothing to migrate (beads_mobilemusic-zzfn).
    @MainActor
    func testTheMigrationIsOnlyDoneWhenTheItemsCouldBeRead() throws {
        let suite = "KeychainSaveTests.migration"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.removePersistentDomain(forName: suite)
        let diagnostics = MigrationDiagnostics(defaults: defaults)
        for status in [errSecInteractionNotAllowed, errSecNotAvailable] {
            KeychainSyncMigrator.migrate(diagnostics: diagnostics, keychain: .init(copyMatching: { _, _ in status }))
            XCTAssertFalse(diagnostics.migrationCompleted)
        }
        KeychainSyncMigrator.migrate(diagnostics: diagnostics, keychain: .init(copyMatching: { _, _ in errSecItemNotFound }))
        XCTAssertTrue(diagnostics.migrationCompleted)
    }

    /// Another device synced its accounts already: they stay, and this device's are added.
    @MainActor
    func testTheMigrationKeepsSyncedAccounts() throws {
        let suite = "KeychainSaveTests.merge"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for canUpdate in [false, true] {
            defaults.removePersistentDomain(forName: suite)
            let diagnostics = MigrationDiagnostics(defaults: defaults)
            var items: [Bool: Data] = [
                false: Data(#"[{"id":"A","name":"old"},{"id":"B"}]"#.utf8), true: Data(#"[{"id":"A","name":"new"},{"id":"C"}]"#.utf8)
            ]
            func isSynced(_ query: CFDictionary) -> Bool {
                (query as? [String: Any])?[kSecAttrSynchronizable as String] as? Bool ?? false
            }
            KeychainSyncMigrator.migrate(diagnostics: diagnostics, keychain: .init(
                copyMatching: { query, result in
                    guard let data = items[isSynced(query)] else { return errSecItemNotFound }
                    result?.pointee = data as CFData
                    return errSecSuccess
                },
                update: { query, changes in
                    guard let data = (changes as? [String: Any])?[kSecValueData as String] as? Data else {
                        return errSecDuplicateItem // the local item can't become a second synced one
                    }
                    guard canUpdate else { return errSecInteractionNotAllowed }
                    items[isSynced(query)] = data
                    return errSecSuccess
                },
                add: { _, _ in errSecDuplicateItem },
                delete: { query in
                    items[isSynced(query)] = nil
                    return errSecSuccess
                }
            ))
            let synced = try XCTUnwrap(items[true])
            let accounts = try XCTUnwrap(JSONSerialization.jsonObject(with: synced) as? [[String: String]])
            XCTAssertEqual(accounts.map { $0["id"] }, canUpdate ? ["A", "C", "B"] : ["A", "C"])
            XCTAssertEqual(accounts.first?["name"], "new")
            XCTAssertEqual(items[false] == nil, canUpdate)
            XCTAssertEqual(diagnostics.migrationCompleted, canUpdate)
        }
    }

    // MARK: - beads_mobilemusic-9per: Audiobookshelf tokens stay on this device

    /// A device-only save never changes a synced item with the same key: it adds its own.
    func testADeviceOnlySaveLeavesSyncedItemsAlone() throws {
        var updateQueries: [[String: Any]] = []
        try KeychainService._save(
            Data("new".utf8), for: "key", service: KeychainService.productionService, deviceOnly: true,
            update: { query, _ in
                updateQueries.append(query as? [String: Any] ?? [:])
                return errSecItemNotFound
            },
            add: { item, _ in
                self.adds.append(item as? [String: Any] ?? [:])
                return errSecSuccess
            }
        )
        XCTAssertEqual(updateQueries.first?[kSecAttrSynchronizable as String] as? Bool, false)
        let item = try XCTUnwrap(adds.first)
        XCTAssertEqual(item[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    /// Stand-in Keychain for the token move: items by key and synced.
    private struct Item: Hashable { let key: String; let synced: Bool }

    private final class Items { var all: [Item: Data]; init(_ all: [Item: Data]) { self.all = all } }

    private func keychain(_ items: Items, addStatus: OSStatus = errSecSuccess,
                          listStatus: OSStatus = errSecSuccess) -> KeychainSyncMigrator.Keychain {
        func attributes(_ query: CFDictionary) -> [String: Any] { query as? [String: Any] ?? [:] }
        return .init(
            copyMatching: { query, result in
                let q = attributes(query)
                let synced = q[kSecAttrSynchronizable as String] as? Bool ?? false
                if q[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String {
                    guard listStatus == errSecSuccess else { return listStatus }
                    let found = items.all.keys.filter { $0.synced == synced }
                        .map { [kSecAttrAccount as String: $0.key] as NSDictionary }
                    if found.isEmpty { return errSecItemNotFound }
                    result?.pointee = found as CFArray
                    return errSecSuccess
                }
                guard let key = q[kSecAttrAccount as String] as? String,
                      let data = items.all[Item(key: key, synced: synced)] else { return errSecItemNotFound }
                result?.pointee = data as CFData
                return errSecSuccess
            },
            add: { item, _ in
                let i = attributes(item)
                guard addStatus == errSecSuccess else { return addStatus }
                XCTAssertEqual(i[kSecAttrAccessible as String] as? String,
                               kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
                items.all[Item(key: i[kSecAttrAccount as String] as! String,
                                   synced: i[kSecAttrSynchronizable as String] as? Bool ?? false)] = i[kSecValueData as String] as? Data
                return errSecSuccess
            },
            delete: { query in
                let q = attributes(query)
                items.all[Item(key: q[kSecAttrAccount as String] as! String,
                                   synced: q[kSecAttrSynchronizable as String] as? Bool ?? false)] = nil
                return errSecSuccess
            }
        )
    }

    @MainActor
    func testSyncedTokensMoveToThisDevice() {
        let items = Items([
            Item(key: "abs.tokens.A", synced: true): Data("A".utf8),
            Item(key: "providers", synced: true): Data("accounts".utf8),
        ])
        KeychainSyncMigrator.moveTokensToThisDevice(keychain(items))
        XCTAssertEqual(items.all, [
            Item(key: "abs.tokens.A", synced: false): Data("A".utf8),
            Item(key: "providers", synced: true): Data("accounts".utf8),  // accounts still sync
        ])
    }

    /// Never sign anyone out: a failed copy keeps the synced item, for the next launch.
    @MainActor
    func testTokensThatCannotBeCopiedStaySynced() {
        let items = Items([Item(key: "abs.tokens.A", synced: true): Data("A".utf8)])
        KeychainSyncMigrator.moveTokensToThisDevice(keychain(items, addStatus: errSecInteractionNotAllowed))
        XCTAssertEqual(items.all, [Item(key: "abs.tokens.A", synced: true): Data("A".utf8)])
        KeychainSyncMigrator.moveTokensToThisDevice(keychain(items, listStatus: errSecInteractionNotAllowed))
        XCTAssertEqual(items.all, [Item(key: "abs.tokens.A", synced: true): Data("A".utf8)])
        KeychainSyncMigrator.moveTokensToThisDevice(keychain(items))
        XCTAssertEqual(items.all, [Item(key: "abs.tokens.A", synced: false): Data("A".utf8)])
    }

    /// This device has its own: a different synced copy is an older version's on another device,
    /// left to it. The same one is what an earlier move here didn't get to delete.
    @MainActor
    func testThisDevicesTokensWinAndAnotherDevicesAreLeftAlone() {
        let items = Items([
            Item(key: "abs.tokens.A", synced: true): Data("other".utf8),
            Item(key: "abs.tokens.A", synced: false): Data("mine".utf8),
            Item(key: "abs.tokens.B", synced: true): Data("B".utf8),
            Item(key: "abs.tokens.B", synced: false): Data("B".utf8),
        ])
        KeychainSyncMigrator.moveTokensToThisDevice(keychain(items))
        XCTAssertEqual(items.all, [
            Item(key: "abs.tokens.A", synced: true): Data("other".utf8),
            Item(key: "abs.tokens.A", synced: false): Data("mine".utf8),
            Item(key: "abs.tokens.B", synced: false): Data("B".utf8),
        ])
    }

    func testAFailedAddIsReported() {
        addStatus = errSecNotAvailable
        XCTAssertThrowsError(try save("new"))
    }
}
