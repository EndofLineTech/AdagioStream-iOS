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
        XCTAssertEqual(manager.error, "Your saved accounts can't be read right now. Unlock the device and try again.")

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

    // MARK: - Helpers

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
