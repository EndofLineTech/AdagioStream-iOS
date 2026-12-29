import MediaPlayer
import XCTest
@testable import AdagioStream

// beads_mobilemusic-aqz.3: RemoteCommandConfigurator owns the remote-command
// targets. Driven through fake commands (MPRemoteCommand targets can't be
// inspected, and MPRemoteCommandEvent can't be constructed, in a test) and a
// fake target that records dispatch.

private final class FakeCommand: RemoteCommandHandle {
    var isEnabled = true
    private(set) var handlers: [UUID: (Double?) -> MPRemoteCommandHandlerStatus] = [:]

    func addTarget(action: @escaping (Double?) -> MPRemoteCommandHandlerStatus) -> Any {
        let token = UUID()
        handlers[token] = action
        return token
    }

    func removeTarget(_ target: Any?) {
        if let token = target as? UUID { handlers[token] = nil }
    }

    func fire(positionTime: Double? = nil) -> [MPRemoteCommandHandlerStatus] {
        handlers.values.map { $0(positionTime) }
    }
}

@MainActor
private final class FakeTarget: RemoteCommandTarget {
    var playbackSource: PlaybackSource?
    var currentAudiobook: Audiobook?
    var calls: [String] = []
    var onCall: (() -> Void)?

    private func record(_ name: String) { calls.append(name); onCall?() }
    func playPressed() { record("playPressed") }
    func pause() { record("pause") }
    func togglePlayPause() { record("togglePlayPause") }
    func stopFromUser() { record("stopFromUser") }
    func skipToNextChapter() { record("skipToNextChapter") }
    func skipToPreviousChapter() { record("skipToPreviousChapter") }
    func playNextInQueue() { record("playNextInQueue") }
    func playPreviousInQueue() { record("playPreviousInQueue") }
    func playNext() { record("playNext") }
    func playPrevious() { record("playPrevious") }
    func seekFromRemoteCommand(toSeconds positionSeconds: Double) { record("seek \(positionSeconds)") }
}

@MainActor
final class RemoteCommandConfiguratorTests: XCTestCase {
    private var c: RemoteCommandConfigurator.Commands!
    private var all: [FakeCommand] = []
    private var configurator: RemoteCommandConfigurator!
    private var target: FakeTarget!

    override func setUp() async throws {
        all = (0..<11).map { _ in FakeCommand() }
        c = RemoteCommandConfigurator.Commands(
            play: all[0], pause: all[1], togglePlayPause: all[2], stop: all[3],
            nextTrack: all[4], previousTrack: all[5],
            skipForward: all[6], skipBackward: all[7], seekForward: all[8], seekBackward: all[9],
            changePlaybackPosition: all[10]
        )
        configurator = RemoteCommandConfigurator(commands: c)
        target = FakeTarget()
    }

    private func fake(_ h: RemoteCommandHandle) -> FakeCommand { h as! FakeCommand }

    /// Fires `command` once and waits for the main-actor hop to dispatch.
    private func dispatch(_ command: RemoteCommandHandle) async -> [String] {
        let exp = expectation(description: "dispatched")
        target.onCall = { exp.fulfill() }
        XCTAssertEqual(fake(command).fire(), [.success])
        await fulfillment(of: [exp], timeout: 2)
        target.onCall = nil
        return target.calls
    }

    private func makeChannel() -> Channel {
        Channel(id: "ch-1", name: "KEXP", streamURL: URL(string: "https://example.com/s")!,
                logoURL: nil, group: "", epgChannelID: nil, isFavorite: false,
                providerName: "P", isCustomPlaylist: false)
    }

    private func makeLibrary() -> PlaybackSource {
        .library(queue: [Track(id: "t", albumId: "a", artistId: "r", title: "T", artist: nil, updatedAt: 0)], index: 0)
    }

    // MARK: - Registration

    func testConfigureRegistersExpectedCommandsAndInitialEnabledState() {
        configurator.configure(target: target)

        for h in [c.play, c.pause, c.togglePlayPause, c.stop, c.nextTrack, c.previousTrack, c.changePlaybackPosition] {
            XCTAssertEqual(fake(h).handlers.count, 1)
        }
        for h in [c.skipForward, c.skipBackward, c.seekForward, c.seekBackward] {
            XCTAssertEqual(fake(h).handlers.count, 0)
            XCTAssertFalse(h.isEnabled)
        }
        XCTAssertTrue(c.nextTrack.isEnabled)
        XCTAssertTrue(c.previousTrack.isEnabled)
        XCTAssertFalse(c.changePlaybackPosition.isEnabled)
    }

    func testReconfigureDoesNotDuplicateHandlers() async {
        configurator.configure(target: target)
        configurator.configure(target: target)

        for i in [0, 1, 2, 3, 4, 5, 10] {
            XCTAssertEqual(all[i].handlers.count, 1, "registered command \(i)")
        }
        for i in 6...9 {
            XCTAssertEqual(all[i].handlers.count, 0, "unregistered command \(i)")
        }
        let calls = await dispatch(c.play)
        XCTAssertEqual(calls, ["playPressed"])
    }

    func testTeardownRemovesAllTargets() {
        configurator.configure(target: target)
        configurator.teardown()
        XCTAssertTrue(all.allSatisfy { $0.handlers.isEmpty })
    }

    // MARK: - Per-source enablement

    func testUpdateForSourceTogglesScrubberOnlyForLibrary() {
        configurator.configure(target: target)

        configurator.update(for: makeLibrary())
        XCTAssertTrue(c.changePlaybackPosition.isEnabled)
        XCTAssertTrue(c.nextTrack.isEnabled)
        XCTAssertTrue(c.previousTrack.isEnabled)

        configurator.update(for: .radio(makeChannel()))
        XCTAssertFalse(c.changePlaybackPosition.isEnabled)
        XCTAssertTrue(c.nextTrack.isEnabled)

        configurator.update(for: makeLibrary())
        configurator.update(for: nil)
        XCTAssertFalse(c.changePlaybackPosition.isEnabled)
    }

    // MARK: - Dispatch

    func testTransportCommandsDispatch() async {
        configurator.configure(target: target)
        _ = await dispatch(c.play)
        _ = await dispatch(c.pause)
        _ = await dispatch(c.togglePlayPause)
        let calls = await dispatch(c.stop)
        XCTAssertEqual(calls, ["playPressed", "pause", "togglePlayPause", "stopFromUser"])
    }

    func testNextPreviousRouteToRadioCycling() async {
        configurator.configure(target: target)
        target.playbackSource = .radio(makeChannel())
        _ = await dispatch(c.nextTrack)
        let calls = await dispatch(c.previousTrack)
        XCTAssertEqual(calls, ["playNext", "playPrevious"])
    }

    func testNextPreviousRouteToQueueInLibraryMode() async {
        configurator.configure(target: target)
        target.playbackSource = makeLibrary()
        _ = await dispatch(c.nextTrack)
        let calls = await dispatch(c.previousTrack)
        XCTAssertEqual(calls, ["playNextInQueue", "playPreviousInQueue"])
    }

    func testNextPreviousRouteToChaptersWhenAudiobookActive() async {
        configurator.configure(target: target)
        target.playbackSource = makeLibrary()   // audiobook wins over source
        target.currentAudiobook = Audiobook(id: "b", libraryItemId: "b", libraryId: "l",
                                            title: "B", author: nil, updatedAt: 0)
        _ = await dispatch(c.nextTrack)
        let calls = await dispatch(c.previousTrack)
        XCTAssertEqual(calls, ["skipToNextChapter", "skipToPreviousChapter"])
    }

    func testChangePlaybackPositionSeeksOnlyInLibraryMode() async {
        configurator.configure(target: target)
        let cpp = fake(c.changePlaybackPosition)

        // Not a change-position event (no position) → commandFailed, no dispatch.
        XCTAssertEqual(cpp.fire(), [.commandFailed])

        // Radio: handler succeeds but the main-actor gate drops the seek.
        target.playbackSource = .radio(makeChannel())
        let none = expectation(description: "no seek in radio mode")
        none.isInverted = true
        target.onCall = { none.fulfill() }
        XCTAssertEqual(cpp.fire(positionTime: 42), [.success])
        await fulfillment(of: [none], timeout: 0.3)

        target.playbackSource = makeLibrary()
        let exp = expectation(description: "seek")
        target.onCall = { exp.fulfill() }
        XCTAssertEqual(cpp.fire(positionTime: 42), [.success])
        await fulfillment(of: [exp], timeout: 2)
        XCTAssertEqual(target.calls, ["seek 42.0"])
    }

    // MARK: - Books and episodes scrub the whole item (parity-1yf)

    private func makeBook() -> Audiobook {
        Audiobook(id: "b", libraryItemId: "b", libraryId: "l", title: "B", author: nil, updatedAt: 0)
    }

    func testUpdateForAudiobookEnablesScrubber() {
        configurator.configure(target: target)
        configurator.update(for: .audiobook(makeBook()))
        XCTAssertTrue(c.changePlaybackPosition.isEnabled)
        XCTAssertTrue(c.nextTrack.isEnabled)
        XCTAssertTrue(c.previousTrack.isEnabled)

        configurator.update(for: .radio(makeChannel()))
        XCTAssertFalse(c.changePlaybackPosition.isEnabled)
    }

    func testChangePlaybackPositionSeeksInAudiobookMode() async {
        configurator.configure(target: target)
        target.playbackSource = .audiobook(makeBook())
        let exp = expectation(description: "seek")
        target.onCall = { exp.fulfill() }
        XCTAssertEqual(fake(c.changePlaybackPosition).fire(positionTime: 3600), [.success])
        await fulfillment(of: [exp], timeout: 2)
        XCTAssertEqual(target.calls, ["seek 3600.0"])
    }
}
