#if !os(tvOS)
import XCTest
@testable import AdagioStream

/// What the app writes for the widget, and when it asks for a reload
/// (docs/design/ios-now-playing-widget.md §3 and §4).
@MainActor
final class NowPlayingWidgetWriterTests: XCTestCase {
    private let player = AudioPlayerService.shared
    private var folder: URL!
    private var file: URL!
    private var reloads = 0
    private var images: [String: Data] = [:]
    private var requests: [String] = []

    private let radio = Channel(
        id: "r4", name: "BBC Radio 4",
        streamURL: URL(string: "http://tv.example:8080/live/bob/hunter2/4.ts")!,
        logoURL: URL(string: "http://bob:hunter2@logos.example/4.png?token=s3cret")!,
        group: "Radio", providerName: "bobs-account"
    )

    override func setUp() async throws {
        player.stopFromUser()
        player.error = nil
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("widget-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appendingPathComponent("now-playing")
    }

    override func tearDown() async throws {
        player.stopFromUser()
        player.timeShiftStatus = nil
        player.error = nil
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Helpers

    private func makeWriter() -> NowPlayingWidgetWriter {
        NowPlayingWidgetWriter(url: file, loadArtwork: { [unowned self] url, _ in
            requests.append(url.absoluteString)
            return images[url.absoluteString]
        }, reload: { [unowned self] in reloads += 1 })
    }

    private var shown: NowPlayingSnapshot? { NowPlayingSnapshot.load(from: file) }

    private func wait(_ what: String, line: UInt = #line, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !done(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), what, line: line)
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 500_000_000) }

    private func show(_ channel: Channel, playing: Bool = true) {
        player.currentChannel = channel
        player.playbackSource = .radio(channel)
        player.isBuffering = false
        player.isPlaying = playing
    }

    // MARK: Launch

    func testLaunchReplacesWhatAForceQuitLeftBehind() throws {
        try NowPlayingSnapshot(title: "BBC Radio 4", status: "Playing", isPlaying: true).save(to: file)
        makeWriter().start()
        XCTAssertEqual(shown, .notPlaying)
        XCTAssertEqual(reloads, 1)
    }

    func testLaunchWithNothingNewDoesNotReload() throws {
        try NowPlayingSnapshot.notPlaying.save(to: file)
        makeWriter().start()
        XCTAssertEqual(reloads, 0)
    }

    // MARK: Following the player

    func testFollowsThePlayer() async throws {
        let writer = makeWriter()
        writer.start()
        show(radio)
        try await wait("playing") { shown?.status == "Playing" }
        XCTAssertEqual(shown?.title, "BBC Radio 4")
        player.isPlaying = false
        try await wait("paused") { shown?.status == "Paused" }
        player.stopFromUser()
        try await wait("stopped") { shown == .notPlaying }
        withExtendedLifetime(writer) {}
    }

    /// The time-shift status grows every second. The widget's text doesn't.
    func testReloadsOnlyWhenAShownValueChanges() async throws {
        let writer = makeWriter()
        show(radio, playing: false)
        writer.start()
        try await settle()
        let before = reloads
        for saved in 5...12 {
            player.timeShiftStatus = .held(.paused, saved: TimeInterval(saved))
            player.statusText = "Paused · 0:\(saved) saved"
            writer.update()
        }
        player.isPlaying = true
        writer.update()
        for delay in 5...8 {
            player.timeShiftStatus = .behind(TimeInterval(delay))
            writer.update()
        }
        try await settle()
        XCTAssertEqual(reloads, before + 1, "paused, then playing")
        XCTAssertEqual(shown?.status, "Playing")
    }

    func testMusicAndBooksShowTheirOwnTitle() {
        let writer = makeWriter()
        let track = Track(id: "t", albumId: "a", artistId: "x", title: "Blue in Green", updatedAt: 0)
        player.playbackSource = .library(queue: [track], index: 0)
        player.isPlaying = true
        writer.update()
        XCTAssertEqual(shown?.title, "Blue in Green")

        // Also what an episode is to the player.
        let book = Audiobook(id: "b", libraryItemId: "b", libraryId: "l", title: "Emma", updatedAt: 0)
        player.currentAudiobook = book
        player.playbackSource = .audiobook(book)
        writer.update()
        XCTAssertEqual(shown?.title, "Emma")
        player.currentChapter = AudiobookChapter(id: "c", bookId: "b", title: "Chapter 1", start: 0, end: 10)
        writer.update()
        XCTAssertEqual(shown?.title, "Chapter 1")
        player.currentAudiobook = nil
        player.currentChapter = nil
    }

    // MARK: Artwork

    func testArtworkArrivesInOneMoreReload() async throws {
        let logo = try XCTUnwrap(radio.logoURL).absoluteString
        images[logo] = Data([7, 7, 7])
        let writer = makeWriter()
        show(radio)
        writer.update()
        XCTAssertNil(shown?.artwork)
        XCTAssertEqual(reloads, 1)
        try await wait("artwork") { shown?.artwork == Data([7, 7, 7]) }
        writer.update()
        XCTAssertEqual(reloads, 2)
        XCTAssertEqual(requests, [logo])
    }

    func testArtworkOfThePreviousChannelIsDropped() async throws {
        images[try XCTUnwrap(radio.logoURL).absoluteString] = Data([7])
        let writer = makeWriter()
        show(radio)
        writer.update()
        show(Channel(id: "2", name: "Two", streamURL: radio.streamURL))
        writer.update()
        try await settle()
        XCTAssertEqual(shown?.title, "Two")
        XCTAssertNil(shown?.artwork)
    }

    func testFailedArtworkIsTriedAgainOnlyWhenTheStateChanges() async throws {
        let writer = makeWriter()
        show(radio)
        writer.update()
        try await wait("first try") { requests.count == 1 }
        try await settle()
        for _ in 0..<5 { writer.update() }
        try await settle()
        XCTAssertEqual(requests.count, 1)
        player.isPlaying = false
        writer.update()
        try await wait("second try") { requests.count == 2 }
    }

    #if canImport(UIKit)
    func testArtworkIsSmallAndKeepsItsShape() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let wide = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 500), format: format).image { _ in }
        let data = try XCTUnwrap(NowPlayingWidgetWriter.thumbnail(of: wide))
        let small = try XCTUnwrap(UIImage(data: data))
        XCTAssertEqual(small.size.width * small.scale, 216)
        XCTAssertEqual(small.size.height * small.scale, 108)
        XCTAssertNil(NowPlayingWidgetWriter.thumbnail(of: UIImage()))
    }
    #endif

    // MARK: Nothing sensitive (AC6)

    func testNothingSensitiveIsWritten() async throws {
        images[try XCTUnwrap(radio.logoURL).absoluteString] = Data([7])
        let cover = URL(string: "http://music.example/rest/getCoverArt?u=bob&t=s3cret&s=salty")!
        images[cover.absoluteString] = Data([8])
        let writer = makeWriter()

        show(radio)
        writer.update()
        try await wait("logo") { shown?.artwork == Data([7]) }
        try checkNothingSensitive()

        player.error = "Failed: http://tv.example:8080/live/bob/hunter2/4.ts"
        player.isPlaying = false
        writer.update()
        try checkNothingSensitive()

        let nameless = Channel(id: "n", name: radio.streamURL.absoluteString, streamURL: radio.streamURL)
        show(nameless)
        writer.update()
        XCTAssertEqual(shown?.title, "Adagio Stream")
        try checkNothingSensitive()

        player.currentChannel = nil
        let track = Track(id: "track-id", albumId: "a", artistId: "x", title: "So What", path: "bob/so-what.flac", updatedAt: 0)
        player.playbackSource = .library(queue: [track], index: 0)
        player.nowPlayingArtworkURL = cover
        writer.update()
        try await wait("cover") { shown?.artwork == Data([8]) }
        try checkNothingSensitive()
        player.nowPlayingArtworkURL = nil
    }

    private func checkNothingSensitive(line: UInt = #line) throws {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.map(\.lastPathComponent), ["now-playing"], line: line)
        let data = try Data(contentsOf: file)
        XCTAssertFalse(data.isEmpty, line: line)
        for secret in ["http", "://", "example", "bob", "hunter2", "s3cret", "salty", "token", "track-id"] {
            for encoding in [String.Encoding.utf8, .utf16BigEndian, .utf16LittleEndian] {
                let bytes = try XCTUnwrap(secret.data(using: encoding))
                XCTAssertNil(data.range(of: bytes), "\(secret) was written", line: line)
            }
        }
    }

    // MARK: Delete All My Data (AC5)

    func testClearRemovesTheFileAndKeepsItAway() async throws {
        images[try XCTUnwrap(radio.logoURL).absoluteString] = Data([7])
        let writer = makeWriter()
        writer.start()
        show(radio)
        writer.update()
        // The logo is still on its way.
        player.stopFromUser()
        writer.clear()
        let before = reloads
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try await settle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(reloads, before)
        XCTAssertGreaterThan(before, 0)
    }
}
#endif
