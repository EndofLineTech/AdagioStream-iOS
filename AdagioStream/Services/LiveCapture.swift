import Foundation

/// Our connection to a live station: the only one while a station plays on the
/// buffered path. Works out whether the stream can be buffered at all, then
/// puts its audio into a `TimeShiftStore`, reconnecting per spec §6.
///
/// The server is untrusted: redirects, header, playlist and title sizes, probe
/// time and stored bytes are all bounded, and nothing it sends is logged.
///
/// `@unchecked Sendable`: `store` and `http` are thread-safe, `closed` is a
/// semaphore, and everything else belongs to the capture thread.
final class LiveCapture: @unchecked Sendable {
    enum Event: Sendable {
        /// Recognised, and the first audio is in the store.
        case playable
        /// Not something we can buffer. Our connection is closed: let the player
        /// open the URL itself.
        case direct(String)
        /// No connection or an error status before any audio.
        case failed(String)
        /// In-band song title.
        case title(String)
    }

    private enum Failure: Error {
        case notBufferable(String)
        case dropped(String)
        /// Storage ran out, or a hole in the broadcast. Keep what was saved.
        case storeClosed
        case finished
    }

    private let url: URL
    private let store: TimeShiftStore
    private let http = HTTPStream()
    private let onEvent: @Sendable (Event) -> Void
    private let log = DebugLogger.shared
    private let closed = DispatchSemaphore(value: 0)

    // Capture thread only.
    private var isPlayable = false
    private var format: StreamFormat?
    private var nextSegment: Int?
    /// Bytes already stored of `nextSegment`, for a retry to skip.
    private var partialSegment = 0
    private var needsDiscontinuity = false

    init(url: URL, store: TimeShiftStore, onEvent: @escaping @Sendable (Event) -> Void) {
        self.url = url
        self.store = store
        self.onEvent = onEvent
    }

    /// - Parameter previous: opens nothing until this one's connection is gone,
    ///   because providers often allow one per account.
    func start(after previous: LiveCapture?) {
        let thread = Thread { [self] in
            previous?.waitUntilClosed()
            run()
        }
        thread.name = "timeshift-capture"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Returns at once; the connection closes in the background.
    func cancel() { http.cancel() }

    /// The network changed: don't wait for the old socket to time out.
    func reconnect() { http.dropCurrent() }

    /// Runs `work` once the connection is gone, on a background queue.
    func afterClosing(_ work: @escaping @Sendable () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            waitUntilClosed()
            work()
        }
    }

    /// Bounded, and passes the signal on to any other waiter.
    private func waitUntilClosed() {
        if closed.wait(timeout: .now() + 3) == .success { closed.signal() }
    }

    // MARK: Capture thread

    private func run() {
        defer { closed.signal() }
        var receivedAtRetry: Int64?
        while !http.isCancelled {
            let connectedAt = Date()
            var reason = "server closed"
            do {
                try connect()
            } catch Failure.notBufferable(let why) {
                return end(isPlayable && why != Self.notLive ? nil : .direct(why))
            } catch Failure.storeClosed {
                return end(nil, "storage full or broadcast gap")
            } catch Failure.finished {
                return end(nil, "stream finished")
            } catch Failure.dropped(let why) {
                reason = why
            } catch let error as HTTPStream.Failure {
                // `reconnect()`: nobody's failure, so the retry isn't used up.
                if case .dropped = error { receivedAtRetry = nil }
                if !isPlayable, case .unusable(let why) = error { return end(.direct(why)) }
                reason = error.description
            } catch {
                reason = "error"
            }
            if http.isCancelled { break }
            guard isPlayable else { return end(.failed(reason)) }

            let received = store.snapshot.received
            guard let delay = TimeShift.retryDelay(
                behind: store.isBehind, connectedFor: Date().timeIntervalSince(connectedAt),
                receivedSinceRetry: receivedAtRetry.map { received - $0 }) else { return end(nil, reason) }
            log.log("Live capture dropped (\(reason)) after \(received) bytes, reconnecting in \(Int(delay))s", category: .timeShift)
            receivedAtRetry = received
            // A raw transport stream's clock restarts with the connection.
            if format == .transportStream, nextSegment == nil { needsDiscontinuity = true }
            http.sleep(delay)
        }
        end(nil, "cancelled")
    }

    /// Closes the connection, then says how it ended.
    private func end(_ event: Event?, _ reason: String = "") {
        http.close()
        store.finish()
        if http.isCancelled { return }
        if let event { onEvent(event) } else { log.log("Live capture over (\(reason))", category: .timeShift) }
    }

    private func connect() throws {
        let response = try open(url, timeout: isPlayable ? Constants.TimeShift.reconnectTimeout : 60)
        var body = Body(http: http, filter: ICYFilter(interval: response.icyInterval), onTitle: { [onEvent] in onEvent(.title($0)) })
        let first = try identify(&body, response: response)
        if first.starts(with: Array("#EXTM3U".utf8)) {
            try captureHLS(playlist: try readPlaylist(first, from: &body), at: response.url)
        } else {
            guard nextSegment == nil else { throw Failure.dropped("not a playlist any more") }
            if let length = response.length, length > 0, length < Constants.TimeShift.maxFileBytes, !isPlayable {
                throw Failure.notBufferable("a file, not a live stream")
            }
            try save(first)
            while let data = try body.read(timeout: store.stallLimit) { try save(data) }
        }
    }

    private func open(_ url: URL, timeout: TimeInterval) throws -> HTTPStream.Response {
        let response = try http.open(url, timeout: timeout)
        guard (200..<300).contains(response.status) else { throw Failure.dropped("HTTP \(response.status)") }
        return response
    }

    /// Reads until the stream shows what it is. Returns all that was read.
    private func identify(_ body: inout Body, response: HTTPStream.Response?) throws -> Data {
        var head = Data()
        var deadline: Date?
        while true {
            let timeout = deadline.map { max($0.timeIntervalSinceNow, 0.01) } ?? (isPlayable ? store.stallLimit : 60)
            let data: Data?
            do {
                data = try body.read(timeout: timeout)
            } catch HTTPStream.Failure.stalled where deadline != nil {
                throw Failure.notBufferable("format not recognised in time")
            }
            guard let data else {
                if head.isEmpty { throw Failure.dropped("empty body") }
                // A whole short playlist without a line break, or something odd.
                if head.starts(with: Array("#EXTM3U".utf8)) { return head }
                throw Failure.notBufferable("format not recognised")
            }
            if deadline == nil { deadline = Date().addingTimeInterval(Constants.TimeShift.probeTime) }
            head.append(data)
            let bytes = [UInt8](head.prefix(Constants.TimeShift.probeBytes))
            if response != nil, bytes.starts(with: Array("#EXTM3U".utf8)) { return head }
            if StreamFormat.isRefused(mimeType: response?.mimeType, head: bytes) { throw Failure.notBufferable("format can't be cut") }
            if let frame = StreamFormat.firstFrame(in: bytes) {
                // The player was told the old one.
                if isPlayable, frame.format != format { throw Failure.dropped("another format") }
                format = frame.format
                return head
            }
            if head.count >= Constants.TimeShift.probeBytes { throw Failure.notBufferable("format not recognised") }
        }
    }

    private static let notLive = "faster than real time"

    private func save(_ data: Data) throws {
        guard !data.isEmpty else { return }
        switch store.append(data, at: Date(), discontinuity: needsDiscontinuity) {
        case .stored: break
        case .full: throw Failure.storeClosed
        case .notLive: throw Failure.notBufferable(Self.notLive)
        }
        needsDiscontinuity = false
        if !isPlayable {
            isPlayable = true
            onEvent(.playable)
        }
    }

    // MARK: HLS

    private func readPlaylist(_ first: Data = Data(), from body: inout Body) throws -> HLSPlaylist {
        var data = first
        while let more = try body.read(timeout: Constants.TimeShift.reconnectTimeout) {
            data.append(more)
            if data.count > Constants.TimeShift.maxPlaylistBytes { throw Failure.notBufferable("playlist too large") }
        }
        if data.isEmpty { throw Failure.dropped("empty body") }
        // A stray byte in a title must not make the playlist unreadable.
        // swiftlint:disable:next optional_data_string_conversion
        return HLSPlaylist(String(decoding: data, as: UTF8.self))
    }

    private func load(_ url: URL) throws -> (HLSPlaylist, URL) {
        let response = try open(url, timeout: Constants.TimeShift.reconnectTimeout)
        var body = Body(http: http)
        return (try readPlaylist(from: &body), response.url)
    }

    private func resolve(_ uri: String, _ base: URL) throws -> URL {
        guard let url = URL(string: uri, relativeTo: base)?.absoluteURL, HTTPStream.isHTTP(url) else {
            throw Failure.notBufferable("playlist entry is not http")
        }
        return url
    }

    /// Follows a live playlist and stores its segments back to back.
    private func captureHLS(playlist first: HLSPlaylist, at firstURL: URL) throws {
        var (playlist, url) = (first, firstURL)
        if case .variant(let uri) = playlist { (playlist, url) = try load(resolve(uri, url)) }
        func isStalled() -> Bool { Date().timeIntervalSince(store.snapshot.lastArrival) > store.stallLimit }
        while true {
            guard case .media(let media) = playlist else { throw Failure.notBufferable("this kind of HLS can't be buffered") }
            if nextSegment == nil, media.ended { throw Failure.notBufferable("a finished playlist, not a live stream") }
            if !media.segments.isEmpty { try fetchNew(of: media, relativeTo: url, stalled: isStalled()) }
            if media.ended { throw Failure.finished }
            if isStalled() { throw Failure.dropped("playlist stalled") }
            http.sleep(max(media.target / 2, 0.5))
            (playlist, url) = try load(url)
        }
    }

    private func fetchNew(of media: HLSPlaylist.Media, relativeTo url: URL, stalled: Bool) throws {
        let next = media.nextSequence(after: nextSegment, stalled: stalled)
        let fresh = media.segments.dropFirst(next - media.firstSequence)
        store.setSegments(preroll: nextSegment == nil ? fresh.reduce(0) { $0 + $1.duration } : nil, target: media.target)
        if let expected = nextSegment, next != expected {
            partialSegment = 0
            // Segments went missing, so the timestamps jump.
            if format == .transportStream { needsDiscontinuity = true }
        }
        nextSegment = next
        for segment in fresh {
            if segment.discontinuity, isPlayable, partialSegment == 0 { needsDiscontinuity = true }
            try fetch(segment, relativeTo: url)
        }
    }

    private func fetch(_ segment: HLSPlaylist.Segment, relativeTo base: URL) throws {
        _ = try open(resolve(segment.uri, base), timeout: Constants.TimeShift.reconnectTimeout)
        var body = Body(http: http)
        var skip = partialSegment
        func keep(_ data: Data) throws {
            let known = min(skip, data.count)
            skip -= known
            let fresh = Data(data.dropFirst(known))
            try save(fresh)
            partialSegment += fresh.count
        }
        if !isPlayable { try keep(identify(&body, response: nil)) }
        while let data = try body.read(timeout: store.stallLimit) { try keep(data) }
        nextSegment = (nextSegment ?? 0) + 1
        partialSegment = 0
    }
}

/// The audio of one response: without its ICY header block and titles.
private struct Body {
    let http: HTTPStream
    var filter: ICYFilter?
    var onTitle: (String) -> Void = { _ in }
    private var header: [UInt8]? = []

    init(http: HTTPStream, filter: ICYFilter? = nil, onTitle: @escaping (String) -> Void = { _ in }) {
        self.http = http
        self.filter = filter
        self.onTitle = onTitle
    }

    /// nil at the end of the body.
    mutating func read(timeout: TimeInterval) throws -> Data? {
        while true {
            guard var data = try http.read(timeout: timeout) else { return nil }
            if let seen = header {
                let bytes = seen + data
                let magic = ICYReply.magic.prefix(bytes.count)
                if bytes.starts(with: magic) {
                    guard let reply = ICYReply(bytes) else {
                        if bytes.count > ICYReply.maxHeader { throw HTTPStream.Failure.unusable("malformed ICY reply") }
                        header = bytes
                        continue
                    }
                    guard (200..<300).contains(reply.status) else { throw HTTPStream.Failure.status(reply.status) }
                    filter = ICYFilter(interval: reply.headers["icy-metaint"].flatMap { Int($0) })
                    data = Data(bytes[reply.bodyOffset...])
                } else {
                    data = Data(bytes)
                }
                header = nil
            }
            let audio = filter?.audio(from: data, onTitle: onTitle) ?? data
            if !audio.isEmpty { return audio }
        }
    }
}
