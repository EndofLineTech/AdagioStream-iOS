import XCTest
@testable import AdagioStream

/// Our connection to a station, against a local server.
final class LiveCaptureTests: XCTestCase {
    private var server: LocalStreamServer!
    private var captures: [LiveCapture] = []
    private let events = Events()

    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [LiveCapture.Event] = []
        func add(_ event: LiveCapture.Event) { lock.withLock { list.append(event) } }
        var all: [LiveCapture.Event] { lock.withLock { list } }
        var names: [String] {
            all.map {
                switch $0 {
                case .playable: return "playable"
                case .direct(let why): return "direct: \(why)"
                case .failed(let why): return "failed: \(why)"
                case .title(let title): return "title: \(title)"
                }
            }
        }
        var isDirect: Bool { names.last?.hasPrefix("direct") ?? false }
    }

    override func tearDown() {
        captures.forEach { $0.cancel() }
        server?.stop()
    }

    /// One MP3 frame of `fill`, 417 bytes: 128 kbps.
    private static func frame(_ fill: UInt8) -> Data { Data([0xFF, 0xFB, 0x90, 0x00] + [UInt8](repeating: fill, count: 413)) }
    private static func mp3(_ frames: Int, fill: UInt8 = 0x55) -> Data { (0..<frames).reduce(into: Data()) { data, _ in data += frame(fill) } }

    @discardableResult
    private func capture(_ path: String = "/", user: String? = nil, buffer: TimeInterval = 2, behind: Bool = false,
                         after previous: LiveCapture? = nil) -> TimeShiftStore {
        let store = TimeShiftStore(buffer: buffer)
        store.isBehind = behind
        let capture = LiveCapture(url: server.url(path, user: user), store: store) { [events] in events.add($0) }
        captures.append(capture)
        capture.start(after: previous)
        return store
    }

    /// For waits that only say "eventually". A first connection may take the
    /// app 60 s; on a shared CI Mac it took over 8 s, with nothing wrong.
    /// Waits whose time is what's tested pass their own.
    private static let eventually: TimeInterval = 30

    private func wait(_ timeout: TimeInterval = eventually, _ what: String = "", line: UInt = #line, until done: () -> Bool) {
        // Counted in looks, not by the clock, as in SleepTimerPlayerTests: a test
        // process stalled for seconds doesn't use the time up before the capture
        // thread has had its turn.
        var left = timeout
        while !done(), left > 0 {
            let start = Date()
            Thread.sleep(forTimeInterval: 0.02)
            left -= min(Date().timeIntervalSince(start), 0.1)
        }
        XCTAssertTrue(done(), "timed out \(what); events: \(events.names) requests: \(server?.requests.map(\.path) ?? [])", line: line)
    }

    private func bytes(_ store: TimeShiftStore) -> Data {
        var data = Data()
        while data.count < Int(store.snapshot.received),
              case .data(let next) = store.read(at: Int64(data.count), isFirst: data.isEmpty, isOpen: { true }) { data += next }
        return data
    }

    // MARK: What is buffered

    func testPlainStreamIsStoredByteForByte() {
        let audio = Self.mp3(100)
        server = LocalStreamServer { $0.head("200 OK", ["Content-Type: audio/mpeg"]); $0.send(audio); sleep(2) }
        let store = capture()
        wait { store.snapshot.received == Int64(audio.count) }
        XCTAssertEqual(events.names, ["playable"])
        XCTAssertEqual(bytes(store), audio)
        XCTAssertEqual(server.requests[0].headers["user-agent"], "AdagioStream/1.0")
        XCTAssertNil(server.requests[0].headers["authorization"])
    }

    /// Design: what we can't cut goes to libVLC, after our connection closed.
    func testRefusedFormatsGoDirect() {
        let bodies: [(String, Data)] = [
            ("audio/ogg", Data("OggS".utf8)), ("audio/x-scpls", Data("[playlist]\n".utf8)),
            ("audio/mp4", Data([0, 0, 0, 24]) + Data("ftypisom".utf8)), ("text/html", Data("<html>".utf8)),
            ("application/octet-stream", Data(repeating: 0xFF, count: 70_000)),
        ]
        for (type, body) in bodies {
            server?.stop()
            server = LocalStreamServer { $0.head("200 OK", ["Content-Type: \(type)"]); $0.send(body); while !$0.isHungUp { usleep(10_000) } }
            let before = events.all.count
            capture()
            wait(Self.eventually, type) { events.all.count > before }
            XCTAssertTrue(events.isDirect, type)
            XCTAssertEqual(server.requests.count, 1)
        }
    }

    func testAFileGoesDirect() {
        let audio = Self.mp3(100)
        server = LocalStreamServer { $0.reply(audio, type: "audio/mpeg") }
        capture()
        wait { events.isDirect }
    }

    func testUnrecognisedTrickleGoesDirectInTime() {
        server = LocalStreamServer { $0.head(); while $0.send(Data(repeating: 1, count: 100)) { usleep(100_000) } }
        let start = Date()
        capture()
        wait(9) { events.isDirect }
        XCTAssertLessThan(Date().timeIntervalSince(start), 7)
    }

    // MARK: HTTP

    func testErrorStatusesFail() {
        for status in ["401 Unauthorized", "403 Forbidden", "404 Not Found", "500 Oops", "200 OK"] {
            server?.stop()
            server = LocalStreamServer { $0.head(status) }  // 200 with an empty body
            let before = events.all.count
            capture()
            wait(Self.eventually, status) { events.all.count > before }
            XCTAssertTrue(events.names.last!.hasPrefix("failed"), "\(status): \(events.names)")
            XCTAssertFalse(events.names.last!.contains("127.0.0.1"), "no URL in what gets logged")
        }
    }

    func testCredentialsCookiesAndRedirects() {
        let audio = Self.mp3(50)
        server = LocalStreamServer { connection in
            if connection.request.path == "/start" {
                connection.head("302 Found", ["Location: /real?token=1", "Set-Cookie: session=abc; Path=/", "Content-Length: 0"])
            } else {
                connection.head("200 OK", ["Content-Type: audio/mpeg"])
                connection.send(audio)
                sleep(1)
            }
        }
        let store = capture("/start", user: "me:p%40ss")
        wait { store.snapshot.received > 0 }
        XCTAssertEqual(server.requests.map(\.path), ["/start", "/real?token=1"])
        XCTAssertEqual(server.requests[0].headers["authorization"], "Basic " + Data("me:p@ss".utf8).base64EncodedString())
        XCTAssertEqual(server.requests[1].headers["cookie"], "session=abc")
    }

    /// Credentials stay with the server they were meant for.
    func testRedirectToAnotherHostDoesNotCarryCredentials() {
        let other = LocalStreamServer { $0.head("404 Not Found") }
        defer { other.stop() }
        let target = "http://[::ffff:127.0.0.1]:\(other.port)/x"  // another host, without a name to look up
        server = LocalStreamServer { $0.head("302 Found", ["Location: \(target)", "Content-Length: 0"]) }
        capture("/", user: "me:secret")
        wait { !events.all.isEmpty }
        XCTAssertEqual(other.requests.count, 1)
        XCTAssertNil(other.requests.first?.headers["authorization"])
    }

    func testEndlessAndForeignRedirectsAreRefused() {
        for location in ["/again", "rtmp://127.0.0.1/x", "file:///etc/passwd"] {
            server?.stop()
            server = LocalStreamServer { $0.head("302 Found", ["Location: \(location)", "Content-Length: 0"]) }
            let before = events.all.count
            capture()
            wait(Self.eventually, location) { events.all.count > before }
            // URLSession itself fails the last one: an error, as for a dead server.
            XCTAssertTrue(events.isDirect || events.names.last!.hasPrefix("failed"), "\(location): \(events.names)")
            XCTAssertLessThanOrEqual(server.requests.count, Constants.TimeShift.maxRedirects + 1)
        }
    }

    // MARK: Titles

    func testICYTitlesAreRemovedAndReported() {
        let audio = Self.mp3(40), title = Data("StreamTitle='A - B';".utf8) + Data(count: 12)
        for reply in ["HTTP/1.1 200 OK", "ICY 200 OK"] {
            server?.stop()
            server = LocalStreamServer { connection in
                connection.send(Data("\(reply)\r\nContent-Type: audio/mpeg\r\nicy-metaint: 8000\r\n\r\n".utf8))
                connection.send(audio.prefix(8000) + Data([2]) + title + audio.dropFirst(8000).prefix(8000) + Data([0]))
                sleep(2)
            }
            let store = capture()
            wait(Self.eventually, reply) { store.snapshot.received == 16_000 && events.names.contains("title: A - B") }
            XCTAssertEqual(bytes(store), audio.prefix(16_000), reply)
            XCTAssertEqual(server.requests[0].headers["icy-metadata"], "1")
        }
    }

    // MARK: Drops

    /// Finding 1: data pauses for longer than the old 5 s limit, then goes on.
    func testAStallShorterThanADropIsRiddenOut() {
        server = LocalStreamServer { connection in
            connection.head(); connection.send(Self.mp3(50)); sleep(7); connection.send(Self.mp3(50, fill: 0x22)); sleep(3)
        }
        let store = capture(behind: true)
        wait(11) { store.snapshot.received == Int64(100 * 417) }
        XCTAssertFalse(store.snapshot.finished)
        XCTAssertEqual(server.requests.count, 1)
    }

    func testDropIsRetriedAfterTwoSecondsAndStoredInTheSamePlace() {
        let lock = NSLock(); var count = 0
        server = LocalStreamServer { connection in
            let number = lock.withLock { count += 1; return count }
            connection.head(); connection.send(Self.mp3(50, fill: UInt8(number)))
            if number == 3 { while !connection.isHungUp { usleep(10_000) } }
        }
        let store = capture(behind: true)
        wait(10) { store.snapshot.received == Int64(150 * 417) }
        XCTAssertEqual(bytes(store), Self.mp3(50, fill: 1) + Self.mp3(50, fill: 2) + Self.mp3(50, fill: 3), "each retry that delivered earns the next")
        let dates = server.requests.map(\.date)
        let gap = dates[1].timeIntervalSince(dates[0])
        XCTAssertGreaterThan(gap, 1.9)
        XCTAssertLessThan(gap, 6, "not at the end of some timeout")
        XCTAssertEqual(server.maxOpen, 1)
    }

    func testAFailedRetryEndsTheCaptureButKeepsTheAudio() {
        let lock = NSLock(); var count = 0
        server = LocalStreamServer { connection in
            guard lock.withLock({ count += 1; return count }) == 1 else { connection.head("404 Not Found"); return }
            connection.head(); connection.send(Self.mp3(50))
        }
        let store = capture(behind: true)
        wait { store.snapshot.finished }
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertEqual(store.snapshot.stored, Int64(50 * 417))
        XCTAssertEqual(events.names, ["playable"], "the player finds out when it runs dry")
    }

    /// E6: a network change replaces the connection, not the recording.
    func testNetworkChangeReconnectsAtOnceWhileLive() {
        server = LocalStreamServer { connection in
            connection.head(); while connection.send(Self.mp3(4)) { usleep(100_000) }
        }
        let store = capture()
        wait { store.snapshot.received > 80_000 }
        captures[0].reconnect()
        let before = store.snapshot.received
        wait(3) { server.requests.count == 2 && store.snapshot.received > before + 10_000 }
        XCTAssertFalse(store.snapshot.finished)
    }

    /// The same while the retry of a drop is still waiting for an answer.
    func testNetworkChangeDuringARetryIsNotItsFailure() {
        let lock = NSLock(); var count = 0
        server = LocalStreamServer { connection in
            let number = lock.withLock { count += 1; return count }
            if number == 2 { while !connection.isHungUp { usleep(10_000) }; return }
            connection.head(); connection.send(Self.mp3(50))
            if number == 3 { while !connection.isHungUp { usleep(10_000) } }
        }
        let store = capture()
        wait { server.requests.count == 2 }
        captures[0].reconnect()
        wait(5) { store.snapshot.received == Int64(100 * 417) }
        XCTAssertFalse(store.snapshot.finished)
    }

    /// Whichever arrives first, the refusal or the response that carries it.
    /// The hard order is forced: the reader is suspended while the refusal and
    /// then the 302 come in, so it wakes up to both. (Busy threads made that
    /// likely but not certain, and starved the reader on a 3-core CI machine.)
    func testARefusedRedirectIsNeverJustAStatus() {
        let lock = NSLock()
        var statuses = 0, refusals = 0, readerPort: mach_port_t = 0
        server = LocalStreamServer { connection in
            // Made before the suspension: the reader may not be holding a lock this needs.
            let reply = Data("HTTP/1.1 302 Found\r\nConnection: close\r\nLocation: rtsp://example.invalid/x\r\nContent-Length: 0\r\n\r\n".utf8)
            usleep(200_000)  // the reader is waiting for the answer by now
            let reader = lock.withLock { readerPort }
            thread_suspend(reader)
            connection.send(reply)
            // Both callbacks run meanwhile. If they're slower, the reader sees the
            // refusal first: this open proves less, but can't fail.
            usleep(1_000_000)
            thread_resume(reader)
        }
        let url = server.url("/")
        let finished = expectation(description: "all opened")
        let reader = Thread {
            lock.withLock { readerPort = pthread_mach_thread_np(pthread_self()) }
            for _ in 0..<3 {
                let http = HTTPStream()
                do {
                    _ = try http.open(url, timeout: 5)
                    lock.withLock { statuses += 1 }
                } catch HTTPStream.Failure.unusable {
                    lock.withLock { refusals += 1 }
                } catch {}  // too slow, which says nothing
                http.cancel()
            }
            finished.fulfill()
        }
        reader.start()
        wait(for: [finished], timeout: 60)
        XCTAssertEqual(lock.withLock { statuses }, 0)
        XCTAssertGreaterThan(lock.withLock { refusals }, 0)
    }

    func testNewStationWaitsUntilTheOldConnectionIsClosed() {
        server = LocalStreamServer { connection in
            connection.head(); while connection.send(Self.mp3(4)) { usleep(20_000) }
        }
        capture("/1")
        wait { !events.all.isEmpty }
        for index in 2...5 {
            let previous = captures.last!
            previous.cancel()
            capture("/\(index)", after: previous)
        }
        wait { server.requests.last?.path == "/5" }
        XCTAssertEqual(server.maxOpen, 1)
    }

    // MARK: HLS

    /// Segment n is 20 frames filled with n. A new one every second.
    private func serveHLS(firstSequence: Int = 10, _ change: @escaping (inout [String], Int) -> Void = { _, _ in }) {
        let start = Date()
        server = LocalStreamServer { connection in
            let path = connection.request.path
            if path.hasSuffix("master.m3u8") {
                return connection.reply(Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nlive/media.m3u8\n".utf8), type: "application/vnd.apple.mpegurl")
            }
            if path.hasSuffix(".m3u8") {
                let first = firstSequence + Int(Date().timeIntervalSince(start))
                var lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:1", "#EXT-X-MEDIA-SEQUENCE:\(first)"]
                for n in first..<first + 5 { lines += ["#EXTINF:1,", "\(n).mp3"] }
                change(&lines, first)
                return connection.reply(Data(lines.joined(separator: "\n").utf8), type: "application/vnd.apple.mpegurl")
            }
            let n = Int(path.split(separator: "/").last!.split(separator: ".")[0])!
            connection.reply(Self.mp3(20, fill: UInt8(n % 200)), type: "audio/mpeg")
        }
    }

    func testHLSSegmentsAreStoredOnceAndInOrder() {
        serveHLS()
        let store = capture("/master.m3u8")
        wait(10) { store.snapshot.received >= Int64(6 * 20 * 417) }
        let data = bytes(store)
        for n in 0..<6 { XCTAssertEqual(data[n * 20 * 417 + 10], UInt8(12 + n), "starts three from the end") }
        XCTAssertEqual(store.cushion, 3, "the initial segments are longer than the 2 s buffer")
        XCTAssertEqual(store.stallLimit, 3)
        let segments = server.requests.map(\.path).filter { $0.hasSuffix(".mp3") }
        XCTAssertEqual(segments.count, Set(segments).count)
        XCTAssertEqual(segments.first, "/live/12.mp3")
    }

    private func segmentRequests() -> [String] { server.requests.map(\.path).filter { $0.hasSuffix(".mp3") } }

    /// Every other playlist comes from a server that is two segments behind.
    func testAPlaylistThatStepsBackRepeatsNothing() {
        let lock = NSLock(); var count = 0
        serveHLS { lines, first in
            guard lock.withLock({ count += 1; return count }) % 2 == 0 else { return }
            lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:1", "#EXT-X-MEDIA-SEQUENCE:\(first - 2)"]
            for n in first - 2..<first + 3 { lines += ["#EXTINF:1,", "\(n).mp3"] }
        }
        let store = capture("/media.m3u8")
        wait(12) { store.snapshot.received >= Int64(8 * 20 * 417) }
        let segments = segmentRequests()
        XCTAssertEqual(segments.count, Set(segments).count, "none fetched twice: \(segments)")
    }

    /// Nor does one that is empty for a moment.
    func testAnEmptyPlaylistIsIgnored() {
        let lock = NSLock(); var count = 0
        serveHLS { lines, _ in
            guard lock.withLock({ count += 1; return count }) % 3 == 0 else { return }
            lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:1", "#EXT-X-MEDIA-SEQUENCE:0"]
        }
        let store = capture("/media.m3u8")
        wait(12) { store.snapshot.received >= Int64(8 * 20 * 417) }
        let segments = segmentRequests()
        XCTAssertEqual(segments.count, Set(segments).count, "none fetched twice: \(segments)")
        XCTAssertEqual(store.cushion, 3)
    }

    /// Not behind, just nothing new: a drop, retried once.
    func testAFrozenPlaylistIsADrop() {
        serveHLS { lines, _ in
            lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:1", "#EXT-X-MEDIA-SEQUENCE:8"]
            for n in 8..<13 { lines += ["#EXTINF:1,", "\(n).mp3"] }
        }
        let store = capture("/media.m3u8")
        wait(12) { store.snapshot.finished }
        XCTAssertEqual(segmentRequests(), ["/10.mp3", "/11.mp3", "/12.mp3"])
    }

    /// Restarted at a number only a little lower: not "behind" for ever.
    func testAServerThatRestartsALittleLowerIsRejoined() {
        let start = Date()
        serveHLS { lines, _ in
            guard Date().timeIntervalSince(start) > 2 else { return }
            lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:1", "#EXT-X-MEDIA-SEQUENCE:8"]
            for n in 8..<13 { lines += ["#EXTINF:1,", "\(n).mp3"] }
        }
        let store = capture("/media.m3u8")
        wait(10) { segmentRequests().contains("/10.mp3") }
        wait(5) { Array(segmentRequests().suffix(3)) == ["/10.mp3", "/11.mp3", "/12.mp3"] }
        XCTAssertFalse(store.snapshot.finished)
    }

    /// libVLC knows Digest. Basic, and any other 401, stays an error.
    func testDigestGoesDirect() {
        server = LocalStreamServer { $0.head("401 Unauthorized", ["WWW-Authenticate: Digest realm=\"r\", nonce=\"n\", qop=\"auth\"", "Content-Length: 0"]) }
        capture(user: "u:p")
        wait { !events.all.isEmpty }
        XCTAssertTrue(events.isDirect, "\(events.names)")
        server.stop()
        server = LocalStreamServer { $0.head("401 Unauthorized", ["WWW-Authenticate: Basic realm=\"r\"", "Content-Length: 0"]) }
        capture(user: "u:p")
        wait { events.all.count == 2 }
        XCTAssertEqual(events.names.last, "failed: HTTP 401")
    }

    func testAnotherFormatAfterAReconnectEndsTheCapture() {
        let lock = NSLock(); var count = 0
        server = LocalStreamServer { connection in
            let isFirst = lock.withLock { count += 1; return count } == 1
            connection.head()
            let packet = Data([0x47] + [UInt8](repeating: 0, count: 187))
            connection.send(isFirst ? Self.mp3(50) : (0..<100).reduce(into: Data()) { data, _ in data += packet })
        }
        let store = capture(behind: true)
        wait { store.snapshot.finished }
        XCTAssertEqual(store.snapshot.received, Int64(50 * 417))
    }

    func testSeveralQualityLevelsGoDirect() {
        server = LocalStreamServer {
            $0.reply(Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\na.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2\nb.m3u8\n".utf8), type: "application/vnd.apple.mpegurl")
        }
        capture()
        wait { events.isDirect }
        XCTAssertEqual(server.requests.count, 1)
    }

    func testFinishedOrForeignPlaylistsGoDirect() {
        for extra in ["#EXT-X-ENDLIST", "#EXT-X-KEY:METHOD=AES-128,URI=\"k\""] {
            server?.stop()
            serveHLS { lines, _ in lines.append(extra) }
            let before = events.all.count
            capture("/media.m3u8")
            wait(Self.eventually, extra) { events.all.count > before }
            XCTAssertTrue(events.isDirect)
        }
        server.stop()
        serveHLS { lines, _ in lines = lines.map { $0.hasSuffix(".mp3") ? "file:///etc/passwd" : $0 } }
        let before = events.all.count
        capture("/media.m3u8")
        wait { events.all.count > before }
        XCTAssertTrue(events.isDirect)
    }

    func testHugePlaylistIsRefused() {
        server = LocalStreamServer { connection in
            connection.head("200 OK", ["Content-Type: application/vnd.apple.mpegurl"])
            connection.send(Data("#EXTM3U\n".utf8))
            while connection.send(Data(repeating: 0x23, count: 100_000)) {}
        }
        capture()
        wait { events.isDirect }
    }

    func testDiscontinuityBreaksTheStream() {
        serveHLS { lines, _ in
            if let index = lines.firstIndex(of: "15.mp3") { lines.insert("#EXT-X-DISCONTINUITY", at: index - 1) }
        }
        let store = capture("/media.m3u8")
        wait(10) { store.snapshot.received >= Int64(5 * 20 * 417) }
        let breakAt = Int64(3 * 20 * 417)
        guard case .discontinuity = store.read(at: breakAt, isFirst: false, isOpen: { true }) else { return XCTFail("no break at 15") }
    }
}
