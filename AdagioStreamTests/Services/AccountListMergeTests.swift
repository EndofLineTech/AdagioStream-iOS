import XCTest
@testable import AdagioStream

/// beads_mobilemusic-itzz: two devices share the account list through iCloud Keychain.
/// A save reads what is stored right then and merges with it. No Keychain is used.
@MainActor
final class AccountListMergeTests: XCTestCase {
    /// What iCloud Keychain holds, shared by both "devices".
    private var stored: Data?
    private var writes = 0

    /// A device: the list it last read or saved, and the one its user changed.
    private struct Device {
        var base: [Provider] = []
    }

    private func account(_ name: String) -> Provider {
        Provider(name: name, type: .xtreamCodes(host: URL(string: "https://\(name.lowercased()).example")!,
                                                username: "demo-user", password: "demo-pass"))
    }

    private func launch() throws -> Device {
        Device(base: try XCTUnwrap(stored.flatMap(AccountList.decode)).known)
    }

    @discardableResult
    private func save(_ local: [Provider], on device: inout Device) async throws -> [Provider] {
        let saved = try await AccountList.save(
            local, base: device.base, unknown: [],
            read: { self.stored }, write: { self.stored = $0; self.writes += 1 }
        )
        device.base = saved.known
        return saved.known
    }

    private var storedNames: [String] {
        (stored.flatMap(AccountList.decode)?.known ?? []).map(\.name)
    }

    private func put(_ accounts: [Provider]) throws {
        stored = try JSONEncoder().encode(accounts)
    }

    // MARK: - Additions

    func testAnAccountAddedOnBIsKeptWhenASaves() async throws {
        let x = account("X")
        try put([x])
        var a = try launch()
        var b = try launch()
        let y = account("Y")
        try await save(b.base + [y], on: &b)

        let z = account("Z")
        let saved = try await save(a.base + [z], on: &a)
        XCTAssertEqual(storedNames, ["X", "Y", "Z"])
        XCTAssertEqual(saved.map(\.name), ["X", "Y", "Z"], "A now shows B's account too")
    }

    func testAnEditOnAKeepsTheAccountAddedOnB() async throws {
        try put([account("X")])
        var a = try launch()
        var b = try launch()
        try await save(b.base + [account("Y")], on: &b)

        var edited = a.base
        edited[0].isEnabled = false
        try await save(edited, on: &a)
        XCTAssertEqual(storedNames, ["X", "Y"])
        XCTAssertEqual(stored.flatMap(AccountList.decode)?.known.first?.isEnabled, false)
    }

    // MARK: - Deletions

    func testAnAccountDeletedOnAStaysDeletedWhenBSaves() async throws {
        let x = account("X"), y = account("Y")
        try put([x, y])
        var a = try launch()
        var b = try launch()
        try await save(a.base.filter { $0.id != x.id }, on: &a)

        // B still shows X: its stale list must not bring it back.
        try await save(b.base + [account("Z")], on: &b)
        XCTAssertEqual(storedNames, ["Y", "Z"])
        XCTAssertFalse(b.base.contains { $0.id == x.id })
    }

    func testADeleteHereWinsOverAnEditElsewhere() async throws {
        let x = account("X")
        try put([x])
        var a = try launch()
        var b = try launch()
        var renamed = x
        renamed.name = "X renamed"
        try await save([renamed], on: &b)

        try await save([], on: &a)
        XCTAssertEqual(storedNames, [])
    }

    func testAnEditHereOfAnAccountDeletedElsewhereIsRefused() async throws {
        let x = account("X"), y = account("Y")
        try put([x, y])
        var a = try launch()
        var b = try launch()
        try await save([y], on: &b)
        let before = stored

        var renamed = x
        renamed.name = "X renamed"
        do {
            try await save([renamed, y], on: &a)
            XCTFail("the edit was saved over the delete")
        } catch {
            XCTAssertEqual(error as? AccountList.SaveError, .deletedElsewhere)
        }
        XCTAssertEqual(stored, before)
    }

    // MARK: - Edits

    func testConcurrentEditsOfOneAccount() async throws {
        let x = account("X")
        try put([x])
        var a = try launch()
        var b = try launch()
        var onB = x
        onB.name = "Named on B"
        try await save([onB], on: &b)

        // A didn't change X: B's edit stays.
        try await save(a.base + [account("Y")], on: &a)
        XCTAssertEqual(storedNames, ["Named on B", "Y"])

        // C still has X as it was before B's edit (a stale base) and renames it: the field
        // C changed, the name, is C's.
        var c = Device(base: [x])
        var onC = x
        onC.name = "Named on C"
        try await save([onC], on: &c)
        XCTAssertEqual(storedNames, ["Named on C", "Y"])
    }

    /// Review of PR #65: a stale device that only toggles an account must not write back
    /// its old login over the one changed elsewhere.
    func testOnlyTheFieldsChangedHereAreSaved() async throws {
        let x = account("X")
        try put([x])
        var a = try launch()
        var b = try launch()
        var newLogin = x
        newLogin.type = .xtreamCodes(host: URL(string: "https://x.example")!, username: "demo-user", password: "demo-pass-2")
        try await save([newLogin], on: &a)

        var off = x
        off.isEnabled = false
        try await save([off], on: &b)
        let saved = try XCTUnwrap(stored.flatMap(AccountList.decode)?.known.first)
        XCTAssertEqual(saved.type, newLogin.type, "B's stale login came back")
        XCTAssertFalse(saved.isEnabled)
    }

    func testEditsOfDifferentAccountsAreBothKept() async throws {
        let x = account("X"), y = account("Y")
        try put([x, y])
        var a = try launch()
        var b = try launch()
        var newX = x
        newX.name = "X2"
        try await save([newX, y], on: &b)

        var newY = y
        newY.stripStreamIDs = true
        try await save([x, newY], on: &a)
        let saved = try XCTUnwrap(stored.flatMap(AccountList.decode)).known
        XCTAssertEqual(saved.map(\.name), ["X2", "Y"])
        XCTAssertEqual(saved.last?.stripStreamIDs, true)
    }

    // MARK: - Stored format

    func testAnOlderStoredFormatIsReadAndItsUnknownPartsAreKept() async throws {
        let id = UUID(), newer = UUID()
        // An older build wrote no isEnabled or stripStreamIDs; a newer one added a type and a field.
        let json = """
        [{"id":"\(id.uuidString)","name":"Old","extra":"kept",
          "type":{"m3u":{"url":"https://old.example/list.m3u"}}},
         {"id":"\(newer.uuidString)","name":"Future","type":{"plex":{"host":"https://plex.example"}}},
         "not an account"]
        """
        stored = Data(json.utf8)
        let read = try XCTUnwrap(stored.flatMap(AccountList.decode))
        XCTAssertEqual(read.known.map(\.name), ["Old"])
        XCTAssertEqual(read.known.first?.isEnabled, true)
        XCTAssertEqual(read.unknown.count, 2)

        var device = try launch()
        var edited = device.base
        edited[0].isEnabled = false
        try await save(edited + [account("New")], on: &device)

        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(stored)) as? [Any])
        XCTAssertEqual(entries.count, 4)
        let old = try XCTUnwrap(entries.first as? [String: Any])
        XCTAssertEqual(old["extra"] as? String, "kept", "a field of a newer build survives an edit")
        XCTAssertEqual(old["isEnabled"] as? Bool, false)
        XCTAssertEqual((entries.dropFirst().first as? [String: Any])?["name"] as? String, "Future")
        XCTAssertEqual(entries.dropFirst(2).first as? String, "not an account")
    }

    func testASavedListOfKnownAccountsIsAPlainArrayOfAccounts() async throws {
        var device = Device()
        try await save([account("X")], on: &device)
        // What builds before this one decode.
        let old = try JSONDecoder().decode([Provider].self, from: XCTUnwrap(stored))
        XCTAssertEqual(old.map(\.name), ["X"])
    }

    // MARK: - Failures

    func testAReadFailureAbortsTheSave() async throws {
        try put([account("X")])
        let device = try launch()
        let before = stored
        do {
            _ = try await AccountList.save(
                device.base + [account("Y")], base: device.base, unknown: [],
                read: { throw CocoaError(.fileReadNoPermission) },
                write: { self.stored = $0; self.writes += 1 }
            )
            XCTFail("saved without reading")
        } catch {
            XCTAssertEqual(error as? AccountList.SaveError, .unreadable)
        }
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(stored, before)
    }

    func testStoredDataThatIsNoListIsNeverSavedOver() async throws {
        stored = Data("{\"broken\":".utf8)
        var device = Device()
        do {
            try await save([account("X")], on: &device)
            XCTFail("saved over data it couldn't read")
        } catch {
            XCTAssertEqual(error as? AccountList.SaveError, .notAList)
        }
        XCTAssertEqual(writes, 0)
    }

    /// Review of PR #65: the Keychain may drop the item, and that can't be told from a
    /// Delete All on another device. This device's accounts stay, with its own changes.
    func testNothingStoredAfterAReadKeepsThisDevicesAccounts() async throws {
        let a = account("A"), b = account("B"), n = account("N")
        try put([a, b])
        var device = try launch()
        stored = nil
        try await save([a, b, n], on: &device)
        XCTAssertEqual(storedNames, ["A", "B", "N"])

        stored = nil
        try await save([b, n], on: &device)
        XCTAssertEqual(storedNames, ["B", "N"], "a delete here still counts")
    }

    func testAFailedWriteChangesNothing() async throws {
        try put([account("A")])
        let device = try launch()
        let before = stored
        do {
            _ = try await AccountList.save(
                device.base + [account("N")], base: device.base, unknown: [],
                read: { self.stored }, write: { _ in throw CocoaError(.fileWriteNoPermission) }
            )
            XCTFail("a failed write was reported as saved")
        } catch {
            XCTAssertNil(error as? AccountList.SaveError)
        }
        XCTAssertEqual(stored, before)
    }

    func testNothingStoredIsAnEmptyList() async throws {
        var device = Device()
        try await save([account("X")], on: &device)
        XCTAssertEqual(storedNames, ["X"])
    }
}
