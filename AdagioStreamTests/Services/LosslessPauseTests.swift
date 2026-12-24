#if os(iOS)
import Accelerate
import AVFoundation
import os
import XCTest
@testable import AdagioStream

/// Pausing live radio loses no audio: a local station is played through the
/// real capture, pipe and libVLC, and what comes out of the ring is compared
/// sample by sample with the same station played without a pause.
///
/// The short test always runs. The long ones need real time and
/// `LIVE_RADIO_MEDIA`, a folder with 200 s of non-repeating 48 kHz audio:
/// long.wav, and from it long.mp3, long.aac, long.ts (128 kbps) and hls/.
@MainActor
final class LosslessPauseTests: XCTestCase {
    private let service = AudioPlayerService.shared
    private var speaker: TestSpeaker!
    private var server: LocalStreamServer!
    private var previousBuffer: TimeInterval = 8
    private static var references: [String: [Float]] = [:]

    override func setUp() async throws {
        service.stopFromUser()
        previousBuffer = service.bufferDuration
        service.updateBufferDuration(2)
        speaker = TestSpeaker()
    }

    override func tearDown() async throws {
        service.stopFromUser()
        service.releaseReconnectGuard()
        service.error = nil
        service.updateBufferDuration(previousBuffer)
        service.directStations = []
        speaker?.close()
        server?.stop()
    }

    // MARK: Harness

    private func media(_ name: String) throws -> Data {
        if name == "live-radio-fixture.mp3" {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-radio-fixture", withExtension: "mp3"))
            return try Data(contentsOf: url)
        }
        guard let folder = ProcessInfo.processInfo.environment["LIVE_RADIO_MEDIA"] else {
            throw XCTSkip("needs LIVE_RADIO_MEDIA")
        }
        return try Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(name))
    }

    private func play(_ name: String, duration: Double, type: String = "audio/mpeg", burst: Double = 1) throws {
        let data = try media(name)
        server?.stop()
        server = LocalStreamServer { connection in
            connection.head("200 OK", ["Content-Type: \(type)"])
            connection.stream(data, bytesPerSecond: Double(data.count) / duration, burst: burst)
        }
        start("/live")
    }

    private func start(_ path: String) {
        service.play(channel: Channel(id: UUID().uuidString, name: "Test", streamURL: server.url(path)))
        speaker.clear()
    }

    private func waitForSound(_ seconds: Double, timeout: Double = 25, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while speaker.seconds < seconds, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        guard speaker.seconds >= seconds else {
            XCTFail("only \(speaker.seconds) s of \(seconds) s heard; error=\(service.error ?? "none")", line: line)
            throw CancellationError()
        }
    }

    /// What the pauses added up to, from each hold to the resume() that ends
    /// it; a sleep can take longer than asked. The app reads its clock
    /// somewhere inside resume(), hence a least and a most. Time a starved
    /// runner spends in pause() before the hold, or in resume() after that
    /// clock (audio-session calls), isn't paused time.
    private var paused = (least: 0.0, most: 0.0)

    private func pause(for seconds: Double) async throws {
        let asked = Date()
        service.pause()
        let since = try XCTUnwrap(service.radioHold?.since)
        XCTAssertTrue((asked...Date()).contains(since), "the hold starts when asked")
        let heard = speaker.seconds
        try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        XCTAssertEqual(speaker.seconds, heard, accuracy: 0.15, "silent while paused")
        let resuming = Date()
        service.resume()
        paused.least += resuming.timeIntervalSince(since)
        paused.most += Date().timeIntervalSince(since)
        XCTAssertNil(service.radioHold)
    }

    /// The delay is the pauses added up, as `pause(for:)` bounds them.
    private func assertDelayMatchesPauses(slack: Double = 0, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(service.radioDelay, TimeShift.delay(pauses: paused.least) - slack, "\(paused)", line: line)
        XCTAssertLessThanOrEqual(service.radioDelay, TimeShift.delay(pauses: paused.most) + slack, "\(paused)", line: line)
    }

    private static func offset(of probe: [Float], in samples: [Float], below limit: Int = .max) -> Int? {
        (0..<max(min(samples.count - probe.count, limit), 0)).first { offset in
            samples[offset] == probe[0] && probe.indices.allSatisfy { samples[offset + $0] == probe[$0] }
        }
    }

    /// Fails unless `heard` is one unbroken piece of `reference`.
    private func assertUnbroken(_ heard: [Float], _ reference: [Float], _ what: String, line: UInt = #line) {
        let probe = Array(heard.prefix(2048))
        guard heard.count > 2048, let start = Self.offset(of: probe, in: reference, below: 96_000) else {
            // Says which side is off: heard joined later, or began with other audio.
            let later = Self.offset(of: probe, in: reference)
            let lead = heard.count > 2048 ? Self.offset(of: Array(reference.prefix(2048)), in: heard) : nil
            return XCTFail("\(what): start not found in the reference; heard starts at reference sample \(later.map(String.init) ?? "none"), the reference starts at heard sample \(lead.map(String.init) ?? "none")", line: line)
        }
        let count = min(heard.count, reference.count - start)
        let firstDifference = (0..<count).first { heard[$0] != reference[start + $0] }
        print("ISSUE-FREE? \(what): compared \(count) samples (\(Double(count) / 48_000) s) from reference offset \(start), first difference: \(firstDifference.map(String.init) ?? "none")")
        XCTAssertNil(firstDifference, "\(what): differs at \(Double(firstDifference ?? 0) / 48_000) s", line: line)
        XCTAssertGreaterThanOrEqual(count, heard.count - 4800, "\(what): reference too short", line: line)
    }

    private func reference(_ name: String, duration: Double, type: String = "audio/mpeg", seconds: Double) async throws -> [Float] {
        if let known = Self.references[name], known.count >= Int(seconds * 48_000) { return known }
        try play(name, duration: duration, type: type)
        try await waitForSound(seconds, timeout: seconds + 25)
        let samples = speaker.heard
        service.stopFromUser()
        Self.references[name] = samples
        return samples
    }

    // MARK: Short, always runs

    func testAQuickPauseAndALongerOneLoseNothing() async throws {
        let name = "live-radio-fixture.mp3"
        let reference = try await reference(name, duration: 14, seconds: 9)
        let dropped = VLCAudioCallbackBridge.droppedFrameCount  // counts for the whole process
        try play(name, duration: 14)
        try await waitForSound(1.5)
        XCTAssertNotNil(service.liveStream)
        try await pause(for: 0.3)
        XCTAssertEqual(service.radioDelay, 0)
        XCTAssertFalse(service.isTimeShifted, "a quick pause doesn't flash the LIVE button (E18)")
        try await waitForSound(3)
        try await pause(for: 2.5)
        assertDelayMatchesPauses()
        XCTAssertTrue(service.isTimeShifted)
        try await waitForSound(7)
        assertUnbroken(speaker.heard, reference, "0.3 s + 2.5 s pause")
        service.stopFromUser()
        speaker.clear()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(speaker.seconds, 0, "nothing left over for the next station")
        XCTAssertEqual(VLCAudioCallbackBridge.droppedFrameCount, dropped)
        XCTAssertEqual(server.requests.count, 1, "one connection, one request")
    }

    /// Stations join anywhere, also in the middle of a frame.
    private func checkMidFrameStart(_ name: String, duration: Double, type: String) async throws {
        let whole = try media(name)
        let cut = Data(whole.dropFirst(whole.count / 2 + 57))
        server = LocalStreamServer { connection in
            connection.head("200 OK", ["Content-Type: \(type)"])
            connection.stream(cut, bytesPerSecond: Double(whole.count) / duration, burst: 3)
        }
        start("/live")
        try await waitForSound(2)
        XCTAssertNotNil(service.liveStream, "not handed to the direct path")
        XCTAssertTrue(service.directStations.isEmpty)
    }

    func testMP3JoinedInTheMiddleOfAFrame() async throws {
        try await checkMidFrameStart("live-radio-fixture.mp3", duration: 14, type: "audio/mpeg")
    }

    // MARK: Long

    func testAACJoinedInTheMiddleOfAFrame() async throws { try await checkMidFrameStart("long.aac", duration: 200, type: "audio/aacp") }
    func testTSJoinedInTheMiddleOfAPacket() async throws { try await checkMidFrameStart("long.ts", duration: 200, type: "video/mp2t") }

    private func checkPauses(_ name: String, type: String, pauses: [Double]) async throws {
        let reference = try await reference(name, duration: 200, type: type, seconds: 6 * Double(pauses.count + 1) + 4)
        try play(name, duration: 200, type: type)
        for (index, length) in pauses.enumerated() {
            try await waitForSound(Double(index + 1) * 6)
            try await pause(for: length)
        }
        try await waitForSound(Double(pauses.count + 1) * 6)
        assertUnbroken(speaker.heard, reference, "\(name) pauses \(pauses)")
        assertDelayMatchesPauses(slack: 0.5)
        XCTAssertEqual(server.requests.count, 1)
    }

    func testMP3Pause0_3and10and30() async throws { try await checkPauses("long.mp3", type: "audio/mpeg", pauses: [0.3, 10, 30]) }
    func testMP3Pause110() async throws { try await checkPauses("long.mp3", type: "audio/mpeg", pauses: [110]) }
    func testAACPause0_3and10and30() async throws { try await checkPauses("long.aac", type: "audio/aacp", pauses: [0.3, 10, 30]) }
    func testAACPause110() async throws { try await checkPauses("long.aac", type: "audio/aacp", pauses: [110]) }
    func testTSPause0_3and10and30() async throws { try await checkPauses("long.ts", type: "video/mp2t", pauses: [0.3, 10, 30]) }
    func testTSPause110() async throws { try await checkPauses("long.ts", type: "video/mp2t", pauses: [110]) }

    func testTwentyQuickPauses() async throws {
        let reference = try await reference("long.mp3", duration: 200, seconds: 28)
        try play("long.mp3", duration: 200)
        try await waitForSound(2)
        for index in 0..<20 {
            try await pause(for: 0.3)
            try await waitForSound(2 + Double(index + 1) * 0.7)
        }
        assertUnbroken(speaker.heard, reference, "20 pauses of 0.3 s")
    }

    /// Paused past the cap: continues two minutes plus the cushion before the
    /// newest audio, and says so.
    func testPausePastTheCapStartsTwoMinutesBack() async throws {
        let wav = try samples(of: media("long.wav"))
        try play("long.mp3", duration: 200, burst: 0)
        try await waitForSound(4)
        let connected = try XCTUnwrap(server.requests.first?.date)
        service.pause()
        try await Task.sleep(nanoseconds: 150_000_000_000)
        speaker.clear()
        let played = Date()
        service.resume()
        XCTAssertEqual(service.statusText, "2:00 behind live")
        try await waitForSound(3)
        let heard = Array(speaker.heard[48_000..<96_000])
        let position = locate(heard, in: wav) - 1
        let expected = played.timeIntervalSince(connected) - 120 - 2
        print("ISSUE-FREE? cap: resumed at \(position) s, expected \(expected) s")
        XCTAssertEqual(position, expected, accuracy: 0.7)
        XCTAssertEqual(server.requests.count, 1)
    }

    /// libVLC gone while paused: a new player starts where the listener stopped,
    /// give or take a little, never later by more than the player's own latency.
    func testPlayerGoneWhilePausedReopensNearTheSameSpot() async throws {
        let wav = try samples(of: media("long.wav"))
        try play("long.mp3", duration: 200, burst: 0)
        try await waitForSound(5)
        service.pause()
        try await Task.sleep(nanoseconds: 300_000_000)
        let last = locate(Array(speaker.heard.suffix(48_000)), in: wav) + 1
        service.mediaPlayer.stop()
        try await Task.sleep(nanoseconds: 8_000_000_000)
        speaker.clear()
        service.resume()
        try await waitForSound(1.5)
        let next = locate(Array(speaker.heard.prefix(48_000)), in: wav)
        print("ISSUE-FREE? reopened: stopped at \(last) s, continued at \(next) s")
        XCTAssertEqual(next, last, accuracy: 1)
        XCTAssertEqual(server.requests.count, 1)
    }

    /// Paused in the moment a reopened player is still silent: nothing between
    /// the two pauses may be skipped.
    func testPauseRightAfterReopeningContinuesFromTheSameSpot() async throws {
        let wav = try samples(of: media("long.wav"))
        try play("long.mp3", duration: 200, burst: 0)
        try await waitForSound(5)
        service.pause()
        try await Task.sleep(nanoseconds: 300_000_000)
        let last = locate(Array(speaker.heard.suffix(48_000)), in: wav) + 1
        service.mediaPlayer.stop()
        try await Task.sleep(nanoseconds: 3_000_000_000)
        speaker.clear()
        for _ in 0..<3 {
            service.resume()
            service.pause()
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        service.resume()
        try await waitForSound(1.5)
        let next = locate(Array(speaker.heard.prefix(48_000)), in: wav)
        print("ISSUE-FREE? re-paused: stopped at \(last) s, continued at \(next) s")
        XCTAssertEqual(next, last, accuracy: 1)
    }

    /// The HLS cushion is the segments fetched at the start, when they are
    /// longer than the buffer setting, not both added up. Segments arrive
    /// whole, so the spot is only known to within the cushion: repeat, not lose.
    func testHLSPlayerGoneReopensNearTheSameSpot() async throws {
        let wav = try samples(of: media("long.wav"))
        service.updateBufferDuration(8)
        try playHLS()
        try await waitForSound(10, timeout: 60)
        service.pause()
        try await Task.sleep(nanoseconds: 300_000_000)
        let last = locate(Array(speaker.heard.suffix(48_000)), in: wav) + 1
        service.mediaPlayer.stop()
        try await Task.sleep(nanoseconds: 10_000_000_000)
        speaker.clear()
        service.resume()
        try await waitForSound(1.5)
        let next = locate(Array(speaker.heard.prefix(48_000)), in: wav)
        print("ISSUE-FREE? HLS reopened: stopped at \(last) s, continued at \(next) s, cushion \(service.liveStream?.store.cushion ?? 0)")
        XCTAssertLessThan(next, last + 0.3, "nothing lost")
        XCTAssertGreaterThan(next, last - 12.5, "repeats no more than the cushion")
    }

    private func playHLS() throws {
        let index = try media("hls/index.m3u8")
        let playlist = try XCTUnwrap(String(data: index, encoding: .utf8)).components(separatedBy: "\n")
        let entries = playlist.indices.filter { playlist[$0].hasPrefix("#EXTINF") }.map { [playlist[$0], playlist[$0 + 1]] }
        let files = try entries.map { try media("hls/" + $0[1]) }
        let lock = NSLock()
        var began: Date?
        server?.stop()
        server = LocalStreamServer { connection in
            if connection.request.path.hasSuffix(".ts") {
                let index = Int(connection.request.path.filter(\.isNumber))!
                return connection.reply(files[index], type: "video/mp2t")
            }
            let begin = lock.withLock { began = began ?? Date(); return began! }
            let first = min(Int(Date().timeIntervalSince(begin) / 4), entries.count - 5)
            let lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:4", "#EXT-X-MEDIA-SEQUENCE:\(first)"] + entries[first..<first + 5].flatMap { $0 }
            connection.reply(Data(lines.joined(separator: "\n").utf8), type: "application/vnd.apple.mpegurl")
        }
        start("/live.m3u8")
    }

    func testHLSPauses() async throws {
        try playHLS()
        try await waitForSound(28, timeout: 60)
        let reference = speaker.heard
        service.stopFromUser()
        try playHLS()
        for (index, length) in [0.3, 10, 30, 60].enumerated() {
            try await waitForSound(Double(index + 1) * 5)
            XCTAssertNotNil(service.liveStream)
            try await pause(for: length)
        }
        try await waitForSound(25)
        assertUnbroken(speaker.heard, reference, "HLS pauses 0.3, 10, 30, 60")
        let segments = server.requests.map(\.path).filter { $0.hasSuffix(".ts") }
        XCTAssertEqual(segments.count, Set(segments).count, "each segment fetched once")
        XCTAssertEqual(server.maxOpen, 1)
    }

    /// A transport stream that reconnects restarts its clock: play up to the
    /// break, then go on from there with a new player.
    func testTSReconnectWhileBehindPlaysBothSides() async throws {
        let wav = try samples(of: media("long.wav"))
        let data = try media("long.ts")
        let rate = Double(data.count) / 200
        let lock = NSLock()
        var count = 0
        server = LocalStreamServer { connection in
            let number = lock.withLock { count += 1; return count }
            connection.head("200 OK", ["Content-Type: video/mp2t"])
            // The second connection is a different part of the recording.
            if number == 1 { connection.stream(data, bytesPerSecond: rate, burst: 1, stopAt: 14) } else {
                connection.stream(Data(data.dropFirst(Int(100 * rate) / 188 * 188)), bytesPerSecond: rate, burst: 1)
            }
        }
        start("/live")
        try await waitForSound(3)
        try await pause(for: 5)
        try await waitForSound(18, timeout: 40)
        let heard = speaker.heard
        // The last second before the break and the first after it were heard.
        XCTAssertEqual(locate(Array(heard[(10 * 48_000)..<(11 * 48_000)]), in: wav), 10, accuracy: 0.5)
        let after = locate(Array(heard.suffix(48_000)), in: wav)
        print("ISSUE-FREE? TS break: after it at \(after) s, total heard \(Double(heard.count) / 48_000) s")
        XCTAssertGreaterThan(after, 100)
        XCTAssertEqual(service.radioDelay, 5, accuracy: 0.5)
        XCTAssertEqual(Double(heard.count) / 48_000 - (after + 1 - 100), 14, accuracy: 0.7, "all of the first part was heard")
        XCTAssertEqual(server.requests.count, 2)
    }

    /// Without the buffer, libVLC opens the station itself.
    func testADirectStationThatCannotOpenAtFirst() async throws {
        let audio = try media("live-radio-fixture.mp3")
        for status in ["403 Forbidden", "503 Busy"] {
            server?.stop()
            let wasProbed = OSAllocatedUnfairLock(initialState: false)
            server = LocalStreamServer { connection in
                if connection.request.method == "HEAD" { wasProbed.withLock { $0 = true } }
                guard status.hasPrefix("503"), connection.request.method == "GET", wasProbed.withLock({ $0 }) else {
                    return _ = connection.head(status)
                }
                connection.head("200 OK", ["Content-Type: audio/mpeg"])
                connection.stream(audio, bytesPerSecond: 8000, burst: 3)
            }
            service.directStations = [server.url("/x")]
            service.error = nil
            speaker.clear()
            service.play(channel: Channel(id: status, name: "E", streamURL: server.url("/x")))
            let start = Date()
            while service.error == nil, speaker.seconds < 0.3, Date().timeIntervalSince(start) < 20 {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            if status.hasPrefix("403") {
                XCTAssertEqual(service.error, "Authentication failed — check your provider credentials.")
                XCTAssertFalse(service.isBuffering)
            } else {
                XCTAssertNil(service.error)
                XCTAssertGreaterThan(speaker.seconds, 0.2)
            }
            service.stopFromUser()
            service.releaseReconnectGuard()
        }
    }

    /// The buffered path must fail with the same words as the old one.
    func testErrorsReadTheSameOnBothPaths() async throws {
        _ = try media("long.mp3")  // skips without the media folder: slow
        for status in ["401 Unauthorized", "403 Forbidden", "404 Not Found", "500 Error", "200 OK", "refused"] {
            var messages: [String] = []
            for direct in [true, false] {
                server?.stop()
                server = LocalStreamServer { $0.head(status) }
                let url = status == "refused" ? URL(string: "http://127.0.0.1:1/x")! : server.url("/x")
                service.directStations = direct ? [url] : []
                service.error = nil
                let start = Date()
                service.play(channel: Channel(id: UUID().uuidString, name: "E", streamURL: url))
                while service.error == nil, Date().timeIntervalSince(start) < 75 { try await Task.sleep(nanoseconds: 100_000_000) }
                messages.append(service.error ?? "none")
                print("ISSUE-FREE? \(status) \(direct ? "direct" : "buffered"): \(service.error ?? "none") after \(Int(Date().timeIntervalSince(start))) s, \(server.requests.count) requests")
                service.stopFromUser()
                service.releaseReconnectGuard()
            }
            XCTAssertEqual(messages[0], messages[1], status)
        }
    }

    // MARK: Ordinary listening, compared with libVLC opening the URL itself

    private func secondsToSound() async throws -> Double {
        let start = Date()
        while speaker.seconds < 0.05, Date().timeIntervalSince(start) < 20 { try await Task.sleep(nanoseconds: 5_000_000) }
        return Date().timeIntervalSince(start)
    }

    func testStartUpTimeAndBitrateMatchTheDirectPath() async throws {
        for (name, type, bursts) in [("long.mp3", "audio/mpeg", [0.0, 4]), ("long.aac", "audio/aacp", [0.0, 4]), ("long.ts", "video/mp2t", [4.0])] {
            for burst in bursts {
                var medians: [Double] = [], bitrates: [Double] = []
                for direct in [true, false] {
                    var times: [Double] = []
                    for round in 0..<(burst == 0 ? 5 : 10) {
                        service.lastTeardownTime = .distantPast
                        let data = try media(name)
                        server?.stop()
                        server = LocalStreamServer { $0.head("200 OK", ["Content-Type: \(type)"]); $0.stream(data, bytesPerSecond: Double(data.count) / 200, burst: burst) }
                        service.directStations = direct ? [server.url("/live")] : []
                        start("/live")
                        times.append(try await secondsToSound())
                        XCTAssertEqual(service.liveStream == nil, direct)
                        if round == 0 {
                            try await waitForSound(8)
                            bitrates.append(service.streamBitrateKbps)
                        }
                        service.stopFromUser()
                    }
                    medians.append(times.sorted()[times.count / 2])
                }
                print("ISSUE-FREE? start-up \(name) burst \(burst): direct \(medians[0]) s, buffered \(medians[1]) s; bitrate \(bitrates)")
                XCTAssertEqual(medians[1], medians[0], accuracy: 0.3, "\(name) burst \(burst)")
            }
        }
    }

    func testRapidSwitchingLeaksNothing() async throws {
        let data = try media("long.mp3")
        server = LocalStreamServer { $0.head("200 OK", ["Content-Type: audio/mpeg"]); $0.stream(data, bytesPerSecond: 16_000, burst: 3) }
        func openFiles() -> Int { (0..<1024).filter { fcntl($0, F_GETFD) != -1 }.count }
        func switchStations(_ count: Int) async throws {
            for index in 0..<count {
                service.lastTeardownTime = .distantPast  // no debounce: really opens each one
                start("/\(index)")
                try await Task.sleep(nanoseconds: UInt64.random(in: 20...400) * 1_000_000)
            }
            try await waitForSound(1)
            service.stopFromUser()
            try await Task.sleep(nanoseconds: 3_000_000_000)
        }
        try await switchStations(5)
        let before = openFiles()
        try await switchStations(50)
        print("ISSUE-FREE? 50 switches: open files \(before) -> \(openFiles()), most connections at once \(server.maxOpen)")
        XCTAssertLessThanOrEqual(openFiles(), before + 3)
        XCTAssertEqual(server.maxOpen, 1)
    }

    private func samples(of wav: Data) -> [Float] {
        wav.dropFirst(78).withUnsafeBytes { raw in
            (0..<raw.count / 4).map { Float(raw.loadUnaligned(fromByteOffset: $0 * 4, as: Int16.self)) / 32_768 }
        }
    }

    /// Where `piece` is in `whole`, in seconds, by correlation at 1/8 rate.
    private func locate(_ piece: [Float], in whole: [Float]) -> Double {
        func thin(_ x: [Float]) -> [Float] { stride(from: 0, to: x.count - 8, by: 8).map { vDSP.mean(x[$0..<$0 + 8]) } }
        let small = thin(piece), big = thin(whole)
        var result = [Float](repeating: 0, count: big.count - small.count)
        vDSP_conv(big, 1, small, 1, &result, 1, vDSP_Length(result.count), vDSP_Length(small.count))
        return Double(vDSP.indexOfMaximum(result).0) * 8 / 48_000
    }
}
#endif
