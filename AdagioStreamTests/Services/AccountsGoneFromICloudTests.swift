import XCTest
@testable import AdagioStream

/// parity-373: the account list is gone from iCloud Keychain while this device still has
/// accounts. The user is asked whether to keep them here or remove them here too.
@MainActor
final class AccountsGoneFromICloudTests: XCTestCase {
    /// What iCloud Keychain holds, and this device's own copy.
    private var synced: Data?
    private var copy: Data?
    private var syncedIsReadable = true
    private var copyIsReadable = true
    private var syncedWrites = 0

    private struct Locked: Error {}

    private func account(_ name: String) -> Provider {
        Provider(name: name, type: .xtreamCodes(host: URL(string: "https://\(name.lowercased()).example")!,
                                                username: "demo-user", password: "demo-pass"))
    }

    private func list(_ accounts: [Provider]) throws -> Data { try JSONEncoder().encode(accounts) }

    private func names(_ data: Data?) -> [String]? { data.flatMap(AccountList.decode)?.known.map(\.name) }

    private func launch() async -> ProviderManager {
        let store = ProviderStore(
            read: {
                guard self.syncedIsReadable else { throw Locked() }
                return self.synced
            },
            save: { self.synced = $0; self.syncedWrites += 1 },
            setAside: {},
            readCopy: {
                guard self.copyIsReadable else { throw Locked() }
                return self.copy
            },
            saveCopy: { self.copy = $0 }
        )
        let manager = ProviderManager(
            automaticallyLoad: false,
            customPlaylistManager: CustomPlaylistManager(playlistLoader: { [] }, playlistSaver: { _ in }),
            store: store
        )
        await manager.loadProviders()
        return manager
    }

    // MARK: - When to ask

    func testAsksWhenTheListIsGoneAndThisDeviceHasAccounts() async throws {
        copy = try list([account("A")])
        let manager = await launch()
        XCTAssertTrue(manager.accountsGoneFromICloud)
        XCTAssertEqual(manager.providers.map(\.name), ["A"], "shown until the user decides")
        XCTAssertEqual(syncedWrites, 0)
    }

    func testAFailedReadIsNotAnEmptyList() async throws {
        copy = try list([account("A")])
        syncedIsReadable = false
        let manager = await launch()
        XCTAssertFalse(manager.accountsGoneFromICloud)
        XCTAssertEqual(names(copy), ["A"], "the copy is kept")
    }

    /// Review of #136: an unreadable copy is like an unreadable list, never "no copy", so a
    /// later save can't replace it.
    func testAnUnreadableCopyIsLikeALockedList() async throws {
        copy = try list([account("A")])
        copyIsReadable = false
        let manager = await launch()
        XCTAssertFalse(manager.accountsGoneFromICloud)
        XCTAssertEqual(manager.accountsProblem, .locked)
        let added = await manager.deleteProvider(account("X"))
        XCTAssertFalse(added, "no change while the copy can't be read")
        XCTAssertEqual(names(copy), ["A"])
        XCTAssertEqual(syncedWrites, 0)
    }

    func testNoQuestionOnAFreshInstall() async throws {
        let manager = await launch()
        XCTAssertFalse(manager.accountsGoneFromICloud)
        XCTAssertEqual(manager.providers, [])
    }

    /// A stored empty list is a delete elsewhere, which wins as before: no question.
    func testAStoredEmptyListIsNoQuestion() async throws {
        synced = try list([])
        copy = try list([account("A")])
        let manager = await launch()
        XCTAssertFalse(manager.accountsGoneFromICloud)
        XCTAssertEqual(manager.providers, [])
        XCTAssertEqual(names(copy), [])
    }

    func testAReadListBecomesTheCopy() async throws {
        synced = try list([account("A"), account("B")])
        _ = await launch()
        XCTAssertEqual(names(copy), ["A", "B"])
    }

    func testAsksAgainWhenTheAppWasKilledBeforeAnAnswer() async throws {
        copy = try list([account("A")])
        _ = await launch()
        let again = await launch()
        XCTAssertTrue(again.accountsGoneFromICloud)
    }

    /// The app was running when the list went: the next save asks instead of writing.
    func testASaveAfterTheListWentAsksAndWritesNothing() async throws {
        let a = account("A"), b = account("B")
        synced = try list([a, b])
        let manager = await launch()
        synced = nil
        let deleted = await manager.deleteProvider(a)
        XCTAssertFalse(deleted)
        XCTAssertTrue(manager.accountsGoneFromICloud)
        XCTAssertNil(synced)
        XCTAssertEqual(manager.providers.map(\.name), ["A", "B"])
    }

    // MARK: - Keep

    func testKeepWritesTheAccountsBackAndAsksNoMore() async throws {
        copy = try list([account("A")])
        let manager = await launch()
        let kept = await manager.keepAccountsGoneFromICloud()
        XCTAssertTrue(kept)
        XCTAssertFalse(manager.accountsGoneFromICloud)
        XCTAssertEqual(names(synced), ["A"])
        XCTAssertEqual(manager.providers.map(\.name), ["A"])
        let relaunched = await launch()
        XCTAssertFalse(relaunched.accountsGoneFromICloud)
    }

    func testKeepAfterTheListCameBackAddsNoAccountTwice() async throws {
        let a = account("A")
        copy = try list([a])
        let manager = await launch()
        synced = try list([a])
        await manager.keepAccountsGoneFromICloud()
        XCTAssertEqual(names(synced), ["A"])
    }

    /// Review of #136: Keep keeps every account here, also when the list came back without them.
    func testKeepAfterADifferentListCameBackKeepsBoth() async throws {
        copy = try list([account("A"), account("B")])
        let manager = await launch()
        synced = try list([account("N")])
        let kept = await manager.keepAccountsGoneFromICloud()
        XCTAssertTrue(kept)
        XCTAssertEqual(names(synced)?.sorted(), ["A", "B", "N"])
        XCTAssertEqual(manager.providers.map(\.name).sorted(), ["A", "B", "N"])
    }

    func testKeepAfterAPartListCameBackKeepsEveryAccountOnce() async throws {
        let a = account("A"), b = account("B")
        copy = try list([a, b])
        let manager = await launch()
        synced = try list([a])
        await manager.keepAccountsGoneFromICloud()
        XCTAssertEqual(names(synced)?.sorted(), ["A", "B"])
        XCTAssertEqual(manager.providers.map(\.name).sorted(), ["A", "B"])
    }

    /// Review of #136: an account edited elsewhere after the list came back keeps that edit,
    /// and this device's accounts missing from the list are still added back.
    func testKeepKeepsAnEditMadeElsewhereAndAddsTheMissingAccounts() async throws {
        let a = account("A"), b = account("B")
        copy = try list([a, b])
        let manager = await launch()
        var edited = a
        edited.type = .xtreamCodes(host: URL(string: "https://a.example")!, username: "demo-user", password: "new-pass")
        synced = try list([edited])
        await manager.keepAccountsGoneFromICloud()
        let stored = try XCTUnwrap(synced.flatMap(AccountList.decode)?.known)
        XCTAssertEqual(stored.map(\.name).sorted(), ["A", "B"])
        XCTAssertEqual(stored.first { $0.id == a.id }?.type, edited.type, "the newer edit stays")
    }

    func testKeepDeletesNoDownloads() async throws {
        copy = try list([account("A")])
        let manager = await launch()
        var deleted: [String] = []
        manager.deleteDownloads = { deleted.append($0) }
        await manager.keepAccountsGoneFromICloud()
        XCTAssertEqual(deleted, [])
    }

    // MARK: - Remove

    /// Remove deletes the accounts' downloads on this device, and the question says so.
    func testRemoveDeletesTheirDownloadsAndTheQuestionSaysSo() async throws {
        let a = account("A"), b = account("B")
        copy = try list([a, b])
        let manager = await launch()
        var deleted: [String] = []
        manager.deleteDownloads = { deleted.append($0) }
        await manager.removeAccountsGoneFromICloud()
        XCTAssertEqual(Set(deleted), [a.id.uuidString, b.id.uuidString])
        XCTAssertTrue(manager.accountsGoneMessage.contains("downloaded audiobooks and podcast episodes will also be removed"))
    }

    /// beads_mobilemusic-9per: sign-ins are on this device only, so Remove deletes them.
    func testRemoveDeletesTheirSignIns() async throws {
        let books = Provider(name: "Books", type: .audiobookshelf(
            host: URL(string: "https://abs.example.test")!, username: "u", password: "p"))
        copy = try list([books])
        let manager = await launch()
        var cleared: [String] = []
        manager.audiobookshelfAuthMaker = { p in
            AudiobookshelfAuth(host: URL(string: "https://abs.example.test")!, username: "u", password: "p",
                               providerID: p.id.uuidString, loadTokens: { _ in nil }, saveTokens: { _, _ in },
                               clearTokens: { cleared.append($0) })
        }
        let removed = await manager.removeAccountsGoneFromICloud()
        XCTAssertTrue(removed)
        XCTAssertEqual(cleared, ["abs.tokens.\(books.id.uuidString)"])
    }

    /// beads_mobilemusic-9per: an account deleted on another device loses its sign-in here too,
    /// but never because the list couldn't be understood.
    func testAnAccountDeletedElsewhereLosesItsSignInHere() async throws {
        let books = Provider(name: "Books", type: .audiobookshelf(
            host: URL(string: "https://abs.example.test")!, username: "u", password: "p"))
        let other = account("A")
        synced = try list([books, other])
        let manager = await launch()
        var cleared: [String] = []
        manager.audiobookshelfAuthMaker = { p in
            AudiobookshelfAuth(host: URL(string: "https://abs.example.test")!, username: "u", password: "p",
                               providerID: p.id.uuidString, loadTokens: { _ in nil }, saveTokens: { _, _ in },
                               clearTokens: { cleared.append($0) })
        }
        synced = Data("not a list".utf8)
        await manager.loadProviders()
        XCTAssertEqual(cleared, [])
        synced = try list([books, other])
        await manager.loadProviders()
        synced = try list([other])
        await manager.loadProviders()
        XCTAssertEqual(cleared, ["abs.tokens.\(books.id.uuidString)"])
    }

    func testRemoveRemovesThemHereOnlyAndAsksNoMore() async throws {
        copy = try list([account("A"), account("B")])
        let manager = await launch()
        let removed = await manager.removeAccountsGoneFromICloud()
        XCTAssertTrue(removed)
        XCTAssertFalse(manager.accountsGoneFromICloud)
        XCTAssertEqual(manager.providers, [])
        XCTAssertNil(copy)
        XCTAssertEqual(syncedWrites, 0, "nothing is written to iCloud, so no account comes back elsewhere")
        let relaunched = await launch()
        XCTAssertFalse(relaunched.accountsGoneFromICloud)
        XCTAssertEqual(relaunched.providers, [])
    }

    func testRemoveKeepsAListThatCameBack() async throws {
        copy = try list([account("A")])
        let manager = await launch()
        synced = try list([account("A")])
        await manager.removeAccountsGoneFromICloud()
        XCTAssertEqual(manager.providers.map(\.name), ["A"])
        XCTAssertFalse(manager.accountsGoneFromICloud)
    }

    func testRemoveChangesNothingWhenTheListCantBeRead() async throws {
        copy = try list([account("A")])
        let manager = await launch()
        syncedIsReadable = false
        let removed = await manager.removeAccountsGoneFromICloud()
        XCTAssertFalse(removed)
        XCTAssertEqual(manager.providers.map(\.name), ["A"])
        XCTAssertEqual(names(copy), ["A"])
    }
}
