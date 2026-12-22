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

    func testAFailedAddIsReported() {
        addStatus = errSecNotAvailable
        XCTAssertThrowsError(try save("new"))
    }
}
