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
            KeychainSyncMigrator.migrate(diagnostics: diagnostics) { _, _ in status }
            XCTAssertFalse(diagnostics.migrationCompleted)
        }
        KeychainSyncMigrator.migrate(diagnostics: diagnostics) { _, _ in errSecItemNotFound }
        XCTAssertTrue(diagnostics.migrationCompleted)
    }

    func testAFailedAddIsReported() {
        addStatus = errSecNotAvailable
        XCTAssertThrowsError(try save("new"))
    }
}
