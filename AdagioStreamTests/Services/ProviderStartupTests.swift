import XCTest
@testable import AdagioStream

/// beads_mobilemusic-o4eg: accounts changed while the stored ones are still being read,
/// or when they can't be read.
@MainActor
final class ProviderStartupTests: XCTestCase {
    /// Stands in for the Keychain. The first read waits until `finishRead()`.
    @MainActor
    private final class SlowStore {
        var data: Data?
        var isReadable = true
        var isWritable = true
        /// Thrown by `setAside`, which then changes nothing.
        var setAsideError: Error?
        /// What `setAside` kept, in order.
        var setAside: [Data] = []
        let readStarted = XCTestExpectation(description: "read started")
        private var continuation: CheckedContinuation<Void, Never>?
        private var wasRead = false

        var names: [String] {
            let stored = data.flatMap { try? JSONDecoder().decode([Provider].self, from: $0) }
            return (stored ?? []).map(\.name)
        }

        var providerStore: ProviderStore {
            ProviderStore(read: { try await self.read() }, save: { data in
                guard self.isWritable else { throw KeychainService.KeychainError.saveFailed(-25308) }
                self.data = data
            }, setAside: {
                if let error = self.setAsideError { throw error }
                if let data = self.data { self.setAside.append(data) }
                self.data = nil
            })
        }

        private func read() async throws -> Data? {
            let found = data
            if !wasRead {
                wasRead = true
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    readStarted.fulfill()
                }
            }
            guard isReadable else { throw KeychainService.KeychainError.readFailed(-25308) }
            return found
        }

        func finishRead() {
            continuation?.resume()
            continuation = nil
        }
    }

    private let store = SlowStore()
    private let oldFile = Constants.StorageKeys.providers

    override func setUp() async throws { await clear() }
    override func tearDown() async throws { await clear() }

    private func clear() async {
        await PersistenceService.shared.delete(oldFile)
        await PersistenceService.shared.delete(Constants.StorageKeys.enabledGroups)
    }

    /// The CI failure: the read ends after `addProvider` got as far as it can.
    func testAccountAddedDuringTheFirstReadIsKept() async throws {
        for stored in [[], ["Old"]] {
            let store = SlowStore()
            store.data = stored.isEmpty ? nil : try encoded(stored)
            let manager = await startedManager(store)
            await change(store, manager) { await manager.addProvider(self.account("New")) }
            XCTAssertEqual(manager.providers.map(\.name), stored + ["New"])
            XCTAssertEqual(store.names, stored + ["New"])
        }
    }

    func testEditAndDeleteDuringTheFirstReadAreKept() async throws {
        let edited = account("A")
        var renamed = edited
        renamed.name = "A2"
        let removed = account("B")
        store.data = try JSONEncoder().encode([edited, removed])
        let manager = await startedManager(store)
        await change(store, manager) { await manager.updateProvider(renamed) }
        await manager.deleteProvider(removed)
        XCTAssertEqual(manager.providers.map(\.name), ["A2"])
        XCTAssertEqual(store.names, ["A2"])

        let second = SlowStore()
        second.data = try JSONEncoder().encode([edited, removed])
        let other = await startedManager(second)
        await change(second, other) { await other.deleteProvider(removed) }
        XCTAssertEqual(other.providers.map(\.name), ["A"])
        XCTAssertEqual(second.names, ["A"])
    }

    func testUnreadableAccountsAreNeverSavedOver() async throws {
        let old = account("Old")
        store.data = try JSONEncoder().encode([old])
        store.isReadable = false
        let manager = await startedManager(store)
        await change(store, manager) { await manager.addProvider(self.account("New")) }
        await manager.deleteProvider(old)
        XCTAssertEqual(store.names, ["Old"])
        XCTAssertTrue(manager.providers.isEmpty)
        XCTAssertEqual(manager.error, lockedAccounts)

        store.isReadable = true
        await manager.addProvider(account("New"))
        XCTAssertNil(manager.error)
        XCTAssertEqual(manager.providers.map(\.name), ["Old", "New"])
        XCTAssertEqual(store.names, ["Old", "New"])
    }

    /// Accounts from before the Keychain: the old file goes only once they are stored.
    func testOldFileIsKeptWhenItsAccountsCannotBeStored() async throws {
        try await PersistenceService.shared.save([account("Old")], to: oldFile)
        store.isWritable = false
        let manager = await startedManager(store)
        store.finishRead()
        await waitForAccounts(manager)
        XCTAssertEqual(manager.providers.map(\.name), ["Old"])
        let fileIsThere = await PersistenceService.shared.fileExists(oldFile)
        XCTAssertTrue(fileIsThere)
    }

    // MARK: - Failed saves, unreadable accounts (beads_mobilemusic-wx7o)

    func testAFailedSaveChangesNothing() async throws {
        let first = account("A")
        store.data = try JSONEncoder().encode([first, account("B")])
        let manager = await loadedManager(store)
        store.isWritable = false
        var renamed = first
        renamed.name = "A2"
        let changes: [@MainActor () async -> Void] = [
            { await manager.addProvider(self.account("C")) },
            { await manager.updateProvider(renamed) },
            { await manager.deleteProvider(first) },
            { await manager.toggleProviderEnabled(first) },
        ]
        for (index, change) in changes.enumerated() {
            manager.error = nil
            await change()
            let expected = "Your accounts could not be saved on this device, so nothing was changed. Try again."
            XCTAssertEqual(manager.error, expected, "change \(index)")
            XCTAssertEqual(manager.providers.map(\.name), ["A", "B"], "change \(index)")
            XCTAssertTrue(manager.providers.allSatisfy(\.isEnabled), "change \(index)")
            XCTAssertEqual(store.names, ["A", "B"], "change \(index)")
            XCTAssertEqual(manager.channels.map(\.group), ["A", "B"], "change \(index)")
        }
    }

    func testAccountsThatCannotBeDecodedAreNeverSavedOver() async throws {
        for data in [Data("not json".utf8), Data("{}".utf8)] {
            let store = SlowStore()
            store.data = data
            let manager = await loadedManager(store)
            await manager.addProvider(account("New"))
            XCTAssertEqual(store.data, data)
            XCTAssertTrue(manager.providers.isEmpty)
            XCTAssertEqual(manager.error, startOverText)

            // Delete All Data, then the steps AdvancedSettingsView takes.
            store.data = nil
            await manager.loadProviders()
            await manager.loadChannels()
            XCTAssertNil(manager.error)
            await manager.addProvider(account("New"))
            XCTAssertNil(manager.error)
            XCTAssertEqual(store.names, ["New"])
        }
    }

    /// Unknown accounts are written back by every save, so nothing has to be refused.
    func testAccountsCanBeAddedWhenOnlyUnknownOnesAreStored() async throws {
        store.data = Data("[\(unknownAccount)]".utf8)
        let manager = await loadedManager(store)
        XCTAssertEqual(manager.accountsProblem, .undecodable)
        let added = account("New")
        await manager.addProvider(added)
        XCTAssertNil(manager.error)
        XCTAssertNil(manager.accountsProblem)
        XCTAssertEqual(manager.providers.map(\.name), ["New"])
        XCTAssertEqual(try storedNames(), ["Future", "New"])

        await manager.deleteProvider(added)
        XCTAssertEqual(manager.accountsProblem, .undecodable)
        XCTAssertEqual(try storedNames(), ["Future"])
    }

    // MARK: - Start over with accounts only (parity-t68.67, beads_mobilemusic-h7ul)

    private let lockedAccounts = "Your saved accounts can't be read right now. Restart your phone and try again. "
        + "If this keeps happening, start over with Settings → Advanced → Delete All My Data."
    private let startOverText = "Your saved accounts can't be read right now. Restart your phone and try again. "
        + "If this keeps happening, start over with accounts only."

    /// Stored accounts that are not a list: no version of the app can read them, whatever it is.
    func testAccountsNoVersionCanReadAreSetAsideAfterAskingAndNothingElseChanges() async throws {
        for data in [Data(), Data("not json".utf8), Data("{}".utf8), Data("[{\"id\":".utf8)] {
            let store = SlowStore()
            store.data = data
            let manager = await loadedManager(store)
            XCTAssertTrue(manager.offersStartOver)
            XCTAssertEqual(manager.accountsMessage, startOverText)
            let enabledGroups = await PersistenceService.shared.fileExists(Constants.StorageKeys.enabledGroups)

            let started = await manager.startOverWithAccountsOnly()

            XCTAssertTrue(started)
            XCTAssertEqual(store.setAside, [data], "kept as a copy, never deleted")
            XCTAssertNil(manager.accountsProblem)
            XCTAssertFalse(manager.offersStartOver)
            XCTAssertNil(manager.accountsMessage)
            XCTAssertNil(manager.error)
            let enabledGroupsAfter = await PersistenceService.shared.fileExists(Constants.StorageKeys.enabledGroups)
            XCTAssertEqual(enabledGroupsAfter, enabledGroups)
            await manager.addProvider(account("New"))
            XCTAssertNil(manager.error)
            XCTAssertEqual(store.names, ["New"])
        }
    }

    /// The old file from before the Keychain, damaged: the same, as a copy next to it.
    func testADamagedOldAccountsFileIsSetAsideAfterAsking() async throws {
        let url = await PersistenceService.shared.baseDirectoryURL().appendingPathComponent(oldFile)
        try Data("not json".utf8).write(to: url)
        let manager = await loadedManager(store)
        XCTAssertTrue(manager.offersStartOver)

        let started = await manager.startOverWithAccountsOnly()

        XCTAssertTrue(started)
        let fileIsThere = await PersistenceService.shared.fileExists(oldFile)
        XCTAssertFalse(fileIsThere)
        let copies = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(oldFile + ".") && $0.hasSuffix(".unreadable") }
        XCTAssertEqual(copies.count, 1)
        XCTAssertNil(manager.accountsProblem)
        await PersistenceService.shared.deleteSetAsideFiles()
    }

    /// Locked ones can be read after the unlock; a newer version's, after an update.
    func testStartOverIsNeverOfferedForAccountsThatCanBeReadLater() async throws {
        let lockedStore = SlowStore()
        lockedStore.data = try encoded(["A"])
        lockedStore.isReadable = false
        let locked = await loadedManager(lockedStore)
        XCTAssertFalse(locked.offersStartOver)
        XCTAssertEqual(locked.accountsMessage, lockedAccounts)
        await locked.startOverWithAccountsOnly()
        XCTAssertEqual(lockedStore.setAside, [])
        XCTAssertEqual(lockedStore.names, ["A"])

        let newerStore = SlowStore()
        newerStore.data = Data("[\(unknownAccount)]".utf8)
        let newer = await loadedManager(newerStore)
        XCTAssertEqual(newer.accountsProblem, .undecodable)
        XCTAssertFalse(newer.offersStartOver)
        XCTAssertEqual(newer.accountsMessage, "Your saved accounts can't be read by this version of the app. Update the app, "
            + "or start over with Settings → Advanced → Delete All My Data.")
        await newer.startOverWithAccountsOnly()
        XCTAssertEqual(newerStore.setAside, [])
    }

    /// Readable by now, say synced from another device after the button was shown: left alone.
    func testAccountsThatCanBeReadByNowAreLeftAlone() async throws {
        store.data = Data("not json".utf8)
        let manager = await loadedManager(store)
        XCTAssertTrue(manager.offersStartOver)
        store.data = try encoded(["A"])

        let started = await manager.startOverWithAccountsOnly()

        XCTAssertTrue(started)
        XCTAssertEqual(store.setAside, [])
        XCTAssertEqual(store.names, ["A"])
        XCTAssertEqual(manager.providers.map(\.name), ["A"])
    }

    func testStartingOverThatCannotSetTheAccountsAsideChangesNothing() async throws {
        let data = Data("not json".utf8)
        store.data = data
        store.setAsideError = KeychainService.KeychainError.deleteFailed(-25308)
        let manager = await loadedManager(store)

        let started = await manager.startOverWithAccountsOnly()

        XCTAssertFalse(started)
        XCTAssertEqual(manager.error, "Your saved accounts could not be set aside, so nothing was changed. Try again.")
        XCTAssertEqual(store.data, data)
        XCTAssertTrue(manager.offersStartOver)
    }

    /// Review of PR #104: one item was set aside before the other failed, so something did change.
    func testStartingOverThatSetsOnlySomeAsideSaysSo() async throws {
        store.data = Data("not json".utf8)
        store.setAsideError = KeychainService.PartlySetAside(underlying: KeychainService.KeychainError.deleteFailed(-25308))
        let manager = await loadedManager(store)

        let started = await manager.startOverWithAccountsOnly()

        XCTAssertFalse(started)
        XCTAssertEqual(manager.error, "Some of your saved accounts were set aside, but not all of them. Try again.")
    }

    /// The Keychain store: the copy stays on this device, nothing reads it, Delete All removes it.
    func testTheKeychainKeepsTheAccountsAsideUntilDeleteAll() throws {
        let key = Constants.StorageKeys.providers
        let data = Data("not json".utf8)
        KeychainService.deleteAll()
        addTeardownBlock { KeychainService.deleteAll() }
        do {
            try KeychainService.save(data, for: key)
        } catch {
            throw XCTSkip("Keychain unavailable in host environment: \(error)") // CI: CODE_SIGNING_ALLOWED=NO
        }

        try ProviderStore().setAside()

        XCTAssertNil(try KeychainService.read(for: key))
        let copies = keychainItems().filter { $0.key != key }
        XCTAssertEqual(copies.map(\.value), [data])
        XCTAssertTrue(copies.allSatisfy { $0.key.hasPrefix(key + ".") && $0.key.hasSuffix(".unreadable") })
        XCTAssertEqual(accessibility(of: copies.keys.first ?? ""), kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        KeychainService.deleteAll()
        XCTAssertTrue(keychainItems().isEmpty)
    }

    /// Review of PR #104 (P1): an item from before 9nl.1, on this device only, can sit next to the
    /// synced one, and a read gets either. Only the one that is not a list goes, as a copy.
    func testStartingOverKeepsAnOlderListNextToASyncedItemThatIsNotOne() async throws {
        let key = Constants.StorageKeys.providers
        let good = try encoded(["Old"]), bad = Data("not json".utf8)
        KeychainService.deleteAll()
        addTeardownBlock { KeychainService.deleteAll() }
        do {
            try addItem(good, synced: false)
            try addItem(bad, synced: true)
        } catch {
            throw XCTSkip("Keychain unavailable in host environment: \(error)") // CI: CODE_SIGNING_ALLOWED=NO
        }

        try ProviderStore().setAside()

        XCTAssertEqual(item(synced: false), good, "the readable list stays")
        XCTAssertNil(item(synced: true))
        let copies = keychainItems().filter { $0.key != key }
        XCTAssertEqual(copies.map(\.value), [bad])
        XCTAssertEqual(accessibility(of: copies.keys.first ?? ""), kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        let manager = ProviderManager(automaticallyLoad: false, store: ProviderStore())
        await manager.loadProviders()
        XCTAssertEqual(manager.providers.map(\.name), ["Old"])
        XCTAssertNil(manager.accountsProblem)
        KeychainService.deleteAll()
    }

    private func addItem(_ data: Data, synced: Bool) throws {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainService.service,
            kSecAttrAccount as String: Constants.StorageKeys.providers,
            kSecValueData as String: data,
            kSecAttrAccessible as String: synced ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: synced,
        ]
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainService.KeychainError.saveFailed(status) }
    }

    private func accessibility(of account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainService.service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return (result as? [String: Any])?[kSecAttrAccessible as String] as? String
    }

    /// The accounts item that is synced, or the one that is not.
    private func item(synced: Bool) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainService.service,
            kSecAttrAccount as String: Constants.StorageKeys.providers,
            kSecAttrSynchronizable as String: synced,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        var result: AnyObject?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess ? result as? Data : nil
    }

    /// Every item of the test service, by account.
    private func keychainItems() -> [String: Data] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainService.service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return [:] }
        let items = result as? [[String: Any]] ?? []
        return Dictionary(items.compactMap { item in
            (item[kSecAttrAccount as String] as? String).map { ($0, item[kSecValueData as String] as? Data ?? Data()) }
        }) { first, _ in first }
    }

    // MARK: - Another device changed the accounts (beads_mobilemusic-itzz)

    func testAccountsChangedOnAnotherDeviceAreKeptBySaves() async throws {
        let x = account("X"), y = account("Y")
        store.data = try JSONEncoder().encode([x, y])
        let manager = await loadedManager(store)
        // Meanwhile, through iCloud Keychain: Y deleted, Z added.
        store.data = try JSONEncoder().encode([x, account("Z")])
        await manager.addProvider(account("New"))
        XCTAssertNil(manager.error)
        XCTAssertEqual(store.names, ["X", "Z", "New"])
        XCTAssertEqual(manager.providers.map(\.name), ["X", "Z", "New"])
    }

    func testAnEditOfAnAccountDeletedOnAnotherDeviceIsRefused() async throws {
        let x = account("X"), y = account("Y")
        store.data = try JSONEncoder().encode([x, y])
        let manager = await loadedManager(store)
        store.data = try JSONEncoder().encode([y])
        await manager.toggleProviderEnabled(x)
        XCTAssertEqual(manager.error, "This account was deleted, so nothing was changed.")
        XCTAssertEqual(store.names, ["Y"])
        XCTAssertEqual(manager.providers.map(\.name), ["Y"])
    }

    func testAnUpdateOfAnAccountDeletedOnAnotherDeviceIsRefused() async throws {
        let x = account("X"), y = account("Y")
        store.data = try JSONEncoder().encode([x, y])
        let manager = await loadedManager(store)
        store.data = try JSONEncoder().encode([y])
        var renamed = x
        renamed.name = "X2"
        let saved = await manager.updateProvider(renamed)
        XCTAssertFalse(saved)
        XCTAssertEqual(manager.error, "This account was deleted, so nothing was changed.")
        XCTAssertEqual(store.names, ["Y"])
        XCTAssertEqual(manager.providers.map(\.name), ["Y"])
    }

    /// A failed write changes neither the list nor what the next save merges from.
    func testAFailedWriteLeavesTheNextSaveCorrect() async throws {
        let a = account("A"), b = account("B")
        store.data = try JSONEncoder().encode([a, b])
        let manager = await loadedManager(store)
        store.isWritable = false
        let failed = await manager.deleteProvider(a)
        XCTAssertFalse(failed)
        XCTAssertEqual(manager.error, "Your accounts could not be saved on this device, so nothing was changed. Try again.")
        XCTAssertEqual(manager.providers.map(\.name), ["A", "B"])

        store.isWritable = true
        store.data = try JSONEncoder().encode([a, b, account("C")])
        // A delete that works doesn't clear the message of an earlier one: its result tells.
        let deleted = await manager.deleteProvider(b)
        XCTAssertTrue(deleted)
        XCTAssertEqual(store.names, ["A", "C"])
        XCTAssertEqual(manager.providers.map(\.name), ["A", "C"])
    }

    func testASaveIsAbortedWhenTheAccountsCannotBeReadRightThen() async throws {
        store.data = try encoded(["A"])
        let manager = await loadedManager(store)
        let before = store.data
        store.isReadable = false
        await manager.addProvider(account("New"))
        XCTAssertEqual(manager.error, lockedAccounts)
        XCTAssertEqual(store.data, before)
        XCTAssertEqual(manager.providers.map(\.name), ["A"])
    }

    private func storedNames() throws -> [String] {
        let data = try XCTUnwrap(store.data)
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        return stored.compactMap { $0["name"] as? String }
    }

    /// Review of PR #65: Delete All forgets the unknown accounts too, so a later save, which
    /// reads nothing, doesn't bring them back.
    func testDeleteAllForgetsUnknownAccounts() async throws {
        let known = try XCTUnwrap(String(bytes: JSONEncoder().encode(account("A")), encoding: .utf8))
        store.data = Data("[\(known),\(unknownAccount)]".utf8)
        let manager = await loadedManager(store)
        XCTAssertTrue(manager.hasUnknownAccounts)

        manager.resetAfterDeletingAllData()
        store.data = nil
        XCTAssertFalse(manager.hasUnknownAccounts)
        await manager.addProvider(account("New"))
        XCTAssertNil(manager.error)
        XCTAssertEqual(try storedNames(), ["New"])
    }

    func testAnUnknownAccountTypeLeavesTheOthersAndStaysStored() async throws {
        let known: [String] = try ["A", "B"].map { name in
            try XCTUnwrap(String(bytes: JSONEncoder().encode(account(name)), encoding: .utf8))
        }
        store.data = Data("[\(known[0]),\(unknownAccount),\(known[1])]".utf8)
        let manager = await loadedManager(store)
        XCTAssertEqual(manager.providers.map(\.name), ["A", "B"])

        await manager.addProvider(account("C"))
        await manager.deleteProvider(manager.providers[0])
        XCTAssertNil(manager.error)
        let data = try XCTUnwrap(store.data)
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [NSDictionary])
        let names: [String] = stored.compactMap { $0["name"] as? String }
        XCTAssertEqual(Set(names), ["B", "C", "Future"])
        let original = try JSONSerialization.jsonObject(with: Data(unknownAccount.utf8)) as? NSDictionary
        XCTAssertEqual(stored.first { $0["name"] as? String == "Future" }, original)
    }

    /// Started while the Keychain is locked, then pulled to refresh.
    func testLoadingChannelsReadsLockedAccountsAgain() async throws {
        store.data = try encoded(["A"])
        store.isReadable = false
        let manager = await loadedManager(store)
        XCTAssertTrue(manager.providers.isEmpty)
        XCTAssertEqual(manager.error, lockedAccounts)
        // An empty list must not count as "this user has no groups".
        XCTAssertFalse(manager.hasLoadedCompleteRawChannelGroupInventory)

        store.isReadable = true
        await manager.loadChannels()
        XCTAssertNil(manager.error)
        XCTAssertEqual(manager.channels.map(\.group), ["A"])
    }

    #if canImport(UIKit)
    func testUnlockingAndComingToTheForegroundReadLockedAccountsAgain() async throws {
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification, UIScene.willEnterForegroundNotification] {
            let store = SlowStore()
            store.data = try encoded(["A"])
            store.isReadable = false
            let manager = await loadedManager(store)
            store.isReadable = true
            NotificationCenter.default.post(name: name, object: nil)
            let loaded = expectation(description: "channels loaded after \(name.rawValue)")
            let waiting = manager.$channels.first { !$0.isEmpty }.sink { _ in loaded.fulfill() }
            await fulfillment(of: [loaded], timeout: 5)
            waiting.cancel()
            XCTAssertEqual(manager.providers.map(\.name), ["A"])
        }
    }
    #endif

    // MARK: - Helpers

    /// Written by a newer version of the app.
    private let unknownAccount = """
    {"id":"6F0C6C1E-8C5B-4B7E-9B0E-0A1B2C3D4E5F","name":"Future","isEnabled":true,"type":{"jellyfin":{"host":"x","port":8096}}}
    """

    /// A manager that has read the accounts and loaded their channels.
    private func loadedManager(_ store: SlowStore) async -> ProviderManager {
        let manager = await startedManager(store)
        store.finishRead()
        await waitForAccounts(manager)
        await manager.loadChannels()
        return manager
    }

    private func account(_ name: String) -> Provider {
        Provider(name: name, type: .m3u(url: URL(string: "https://example.com/\(name).m3u")!, epgURL: nil))
    }

    private func encoded(_ names: [String]) throws -> Data {
        try JSONEncoder().encode(names.map(account))
    }

    /// A manager whose first read has started and is waiting.
    private func startedManager(_ store: SlowStore) async -> ProviderManager {
        let playlists = CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in })
        let manager = ProviderManager(
            automaticallyLoad: true, customPlaylistManager: playlists, store: store.providerStore
        )
        manager.sxmChannelMatcher = { _, _ in }
        manager.providerChannelLoader = { provider in
            let url = URL(string: "https://example.com/\(provider.name)")!
            return [Channel(id: provider.name, name: provider.name, streamURL: url, group: provider.name)]
        }
        await fulfillment(of: [store.readStarted], timeout: 5)
        return manager
    }

    private func waitForAccounts(_ manager: ProviderManager) async {
        for await isDone in manager.$didHydrateProviders.values where isDone { break }
    }

    /// Runs `action` while the read waits. The steps up to storing the change never leave
    /// the main actor, so `action` is either waiting for the read or has stored its change
    /// before the read is let go.
    private func change(
        _ store: SlowStore, _ manager: ProviderManager, _ action: @escaping @MainActor () async -> Void
    ) async {
        let started = expectation(description: "change started")
        let task = Task {
            started.fulfill()
            await action()
        }
        await fulfillment(of: [started], timeout: 5)
        store.finishRead()
        await task.value
        // Let the first read publish its list, also where nobody waits for it.
        await waitForAccounts(manager)
    }
}
