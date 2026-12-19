import Foundation

/// The bytes of one live station, between our capture and the player's pipe.
///
/// While live it holds only what the player hasn't read plus its cushion, in
/// memory. From the first pause on (`keep()`), or when the player falls far
/// behind reading, it is a rolling window on disk.
///
/// Offsets count bytes since the station was opened and never move. The file is
/// append-only with its head punched out as it ages, and is unlinked as soon as
/// it is open, so nothing is left to sweep up after a crash or force-quit.
///
/// `@unchecked Sendable`: every mutable field is guarded by `condition`.
final class TimeShiftStore: @unchecked Sendable {
    enum AppendResult { case stored, full, notLive }
    enum ReadResult {
        case data(Data)
        /// The stream's timestamps restart at the current offset: the next
        /// byte needs a new player.
        case discontinuity
        /// Nothing more will come.
        case over
        /// The capture is alive but brought nothing for `starvationLimit`.
        case starved
    }

    private let condition = NSCondition()
    private let directory: URL
    /// The player's cache: what is heard arrived this long ago.
    private let buffer: TimeInterval

    private var chunks: [(offset: Int64, data: Data)] = []  // memory mode
    private var fd: Int32 = -1                              // disk mode
    private var wasPaused = false
    /// "At `time`, everything before `offset` had arrived." Ascending. Audio
    /// that arrives in a burst is spread over the gap until the next burst.
    private var marks: [(time: Date, offset: Int64)] = []
    private var discontinuities: [Int64] = []
    private var head: Int64 = 0
    private var end: Int64 = 0
    private var readOffset: Int64 = 0
    private var lastArrival: Date
    private var finished = false
    private var _starvationLimit: TimeInterval?
    private var _isBehind = false
    private var _preroll: TimeInterval = 0
    private var _segmentTarget: TimeInterval?
    private var _window = Constants.TimeShift.maxDuration
    private var _liveStarvations = 0
    private var starvedAt: Int64?
    private var spaceChecked = Date.distantPast
    private let freeBytes: () -> Int
    private let maxBytes: Int64

    /// Punch holes in batches. A multiple of the APFS block size.
    private static let trimUnit: Int64 = 65_536

    init(buffer: TimeInterval, directory: URL = FileManager.default.temporaryDirectory, now: Date = Date(),
         maxBytes: Int64 = Constants.TimeShift.maxBytes, freeBytes: (() -> Int)? = nil) {
        self.buffer = buffer
        self.directory = directory
        self.maxBytes = maxBytes
        self.freeBytes = freeBytes ?? {
            (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity ?? .max
        }
        lastArrival = now
    }

    deinit { if fd >= 0 { close(fd) } }

    /// Builds before 271 left named files behind when killed mid-capture.
    static func removeLegacyFiles(in directory: URL = FileManager.default.temporaryDirectory) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix("timeshift") { try? FileManager.default.removeItem(at: file) }
    }

    // MARK: State

    struct Snapshot {
        let stored: Int64
        /// Bytes ever received.
        let received: Int64
        let lastArrival: Date
        let finished: Bool
        let isOnDisk: Bool
    }

    var snapshot: Snapshot {
        condition.withLock { Snapshot(stored: end - head, received: end, lastArrival: lastArrival, finished: finished, isOnDisk: fd >= 0) }
    }

    #if DEBUG
    /// Bytes occupying disk, for tests. fstat needs a declared privacy reason,
    /// so it stays out of release builds.
    var allocatedBytes: Int64 {
        condition.withLock {
            var info = stat()
            return fd >= 0 && fstat(fd, &info) == 0 ? Int64(info.st_blocks) * 512 : 0
        }
    }
    #endif

    /// How old the audio being heard is without ever pausing: the player's
    /// cache, or the segments an HLS station starts with if they are longer
    /// (the player fills its cache from them).
    var cushion: TimeInterval { condition.withLock { lockedCushion } }
    private var lockedCushion: TimeInterval { max(buffer, _preroll) }

    /// HLS: length of the segments fetched at the start, and the target duration.
    func setSegments(preroll: TimeInterval?, target: TimeInterval) {
        condition.withLock {
            if let preroll { _preroll = preroll }
            _segmentTarget = target
        }
    }

    /// Silence from the server longer than this counts as a drop.
    var stallLimit: TimeInterval { condition.withLock { lockedStallLimit } }
    private var lockedStallLimit: TimeInterval { TimeShift.stallLimit(segmentTarget: _segmentTarget) }

    /// How far back from the edge a listener may be: less than two minutes when
    /// the byte cap has cut the window short.
    var window: TimeInterval { condition.withLock { _window } }

    /// How often the player of a live HLS station ran dry. libVLC's own HLS
    /// does better with such a server.
    var liveStarvations: Int { condition.withLock { _liveStarvations } }

    /// How long a reader waits for data before it gives up. nil = for ever.
    var starvationLimit: TimeInterval? {
        get { condition.withLock { _starvationLimit } }
        set { condition.withLock { _starvationLimit = newValue; condition.broadcast() } }
    }

    /// Paused, interrupted or behind live: decides how drops are handled.
    var isBehind: Bool {
        get { condition.withLock { _isBehind } }
        set { condition.withLock { _isBehind = newValue } }
    }

    /// When the newest audio went out: now while data flows, else when the last
    /// byte came.
    func edge(now: Date) -> Date {
        condition.withLock { !finished && now.timeIntervalSince(lastArrival) <= lockedStallLimit ? now : lastArrival }
    }

    // MARK: Capture side

    /// - Parameter discontinuity: this data doesn't continue the timestamps of
    ///   what came before.
    func append(_ data: Data, at now: Date, discontinuity: Bool = false) -> AppendResult {
        condition.withLock {
            defer { condition.broadcast() }
            guard !finished else { return .full }
            // The app was asleep: what it missed can't be represented, so play
            // what was saved and then rejoin live (E9).
            if wasPaused, now.timeIntervalSince(lastArrival) > lockedStallLimit + Constants.TimeShift.reconnectAllowance {
                finished = true
                return .full
            }
            if marks.isEmpty { marks = [(now, end)] }
            if discontinuity, end > 0 { discontinuities.append(end) }
            let stored: Bool
            if fd >= 0 {
                stored = write(data, at: end)
            } else {
                if let last = chunks.last, last.data.count < 32_768 { chunks[chunks.count - 1].data.append(data) } else { chunks.append((end, data)) }
                stored = true
            }
            guard stored else {
                finished = true
                return .full
            }
            if let last = marks.last, now.timeIntervalSince(last.time) >= 0.25 { marks.append((now, end)) }
            end += Int64(data.count)
            lastArrival = now

            let unread = end - readOffset
            if !wasPaused, !_isBehind, unread > Constants.TimeShift.maxUnreadBytes { return .notLive }
            if fd < 0, unread > Constants.TimeShift.maxMemoryBytes { _ = moveToDisk() }  // without room: memory does while live
            trim(now: now)
            if fd >= 0, now.timeIntervalSince(spaceChecked) >= 10 {
                spaceChecked = now
                if freeBytes() < Constants.TimeShift.minFreeBytes {
                    finished = true  // keep what was saved
                    return .full
                }
            }
            return .stored
        }
    }

    /// No more data will come: readers drain what is left, then see the end.
    func finish() {
        condition.withLock {
            finished = true
            condition.broadcast()
        }
    }

    /// The listener is behind: from here on, keep the whole window on disk.
    /// Returns false when there is no room for it (E17).
    func keep() -> Bool {
        condition.withLock {
            guard fd >= 0 || moveToDisk() else { return false }
            wasPaused = true
            return true
        }
    }

    /// Drops everything and frees the space now, whoever still holds a reference.
    func discard() {
        condition.withLock {
            finished = true
            chunks = []
            head = end
            if fd >= 0 { ftruncate(fd, 0) }
            condition.broadcast()
        }
    }

    // MARK: Player side

    /// What arrived at `position`. Never past the last byte, never before the
    /// oldest kept.
    func startOffset(at position: Date) -> Int64 {
        condition.withLock { min(max(offset(at: position), head), end) }
    }

    /// First whole frame at or after `offset`, for a new player to start at.
    func firstFrame(from offset: Int64) -> (offset: Int64, format: StreamFormat?) {
        let probe = condition.withLock { bytes(at: max(offset, head), count: Constants.TimeShift.probeBytes) }
        guard let frame = StreamFormat.firstFrame(in: [UInt8](probe)) else { return (offset, nil) }
        return (offset + Int64(frame.offset), frame.format)
    }

    /// Whether a player started at `offset` would get anything.
    func canPlay(from offset: Int64) -> Bool { condition.withLock { offset >= head && (!finished || offset < end) } }

    /// Blocks at the live edge, until data arrives or `isOpen` turns false
    /// (`wakeReader()`). `isFirst`: a reader that starts at a discontinuity
    /// isn't stopped by it.
    func read(at offset: Int64, isFirst: Bool, isOpen: () -> Bool) -> ReadResult {
        condition.withLock {
            while isOpen() {
                if !isFirst, discontinuities.contains(offset) { return .discontinuity }
                guard offset >= head else { return .over }  // rolled past the reader
                if offset < end {
                    let next = discontinuities.first { $0 > offset } ?? end
                    let data = bytes(at: offset, count: Int(min(next - offset, 32_768)))
                    guard !data.isEmpty else { return .over }
                    readOffset = offset + Int64(data.count)
                    return .data(data)
                }
                if finished { return .over }
                guard let limit = _starvationLimit else {
                    let dry = lastArrival.addingTimeInterval(lockedCushion)
                    if _preroll == 0 || _isBehind || starvedAt == offset {
                        condition.wait()
                    } else if dry.timeIntervalSinceNow > 0 {
                        _ = condition.wait(until: dry)
                    } else {
                        starvedAt = offset
                        _liveStarvations += 1
                    }
                    continue
                }
                let deadline = lastArrival.addingTimeInterval(limit)
                if deadline.timeIntervalSinceNow <= 0 { return .starved }
                _ = condition.wait(until: deadline)
            }
            return .over
        }
    }

    func wakeReader() { condition.withLock { condition.broadcast() } }

    // MARK: Private (lock held)

    private func offset(at position: Date) -> Int64 {
        guard let next = marks.firstIndex(where: { $0.time > position }) else {
            guard let last = marks.last, lastArrival > last.time else { return end }
            return interpolate(position, from: last, to: (lastArrival, end))
        }
        return next == 0 ? marks[0].offset : interpolate(position, from: marks[next - 1], to: marks[next])
    }

    private func interpolate(_ position: Date, from: (time: Date, offset: Int64), to: (time: Date, offset: Int64)) -> Int64 {
        let fraction = position.timeIntervalSince(from.time) / to.time.timeIntervalSince(from.time)
        return from.offset + Int64(Double(to.offset - from.offset) * min(max(fraction, 0), 1))
    }

    private func bytes(at offset: Int64, count: Int) -> Data {
        let count = Int(min(Int64(count), end - offset))
        guard count > 0 else { return Data() }
        if fd >= 0 {
            var data = Data(count: count)
            let got = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, count, off_t(offset)) }
            return got > 0 ? data.prefix(got) : Data()
        }
        var data = Data(capacity: count)
        for chunk in chunks where chunk.offset + Int64(chunk.data.count) > offset {
            let skip = Int(max(offset - chunk.offset, 0))
            data.append(chunk.data.dropFirst(skip).prefix(count - data.count))
            if data.count == count { break }
        }
        return data
    }

    private func moveToDisk() -> Bool {
        guard freeBytes() >= Constants.TimeShift.minFreeBytes else { return false }
        let path = directory.appendingPathComponent("timeshift-\(UUID().uuidString)").path
        fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return false }
        unlink(path)
        for chunk in chunks where !write(chunk.data, at: chunk.offset) {
            close(fd)
            fd = -1
            return false
        }
        chunks = []
        return true
    }

    private func write(_ data: Data, at offset: Int64) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            var done = 0
            while done < raw.count {
                let count = pwrite(fd, raw.baseAddress! + done, raw.count - done, off_t(offset) + off_t(done))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                done += count
            }
            return true
        }
    }

    private func trim(now: Date) {
        // Slack: a reopened player must find its whole cushion.
        let window = lockedCushion + Constants.TimeShift.slack + (wasPaused ? Constants.TimeShift.maxDuration : 0)
        let cutoff = now.addingTimeInterval(-window)
        // Live: the player hasn't read past this yet. Once paused, age alone
        // decides, because the player reads ahead of what is heard.
        var target = wasPaused ? offset(at: cutoff) : min(offset(at: cutoff), readOffset)
        if wasPaused, end - maxBytes > target {
            target = end - maxBytes
            let oldest = marks.first { $0.offset >= target }?.time ?? now
            // Slack: the cut follows close behind a listener at the far end.
            _window = min(_window, max(now.timeIntervalSince(oldest) - lockedCushion - Constants.TimeShift.slack, 0))
        }
        if fd >= 0 {
            let aligned = target / Self.trimUnit * Self.trimUnit
            guard aligned > head else { return }
            let from = head / Self.trimUnit * Self.trimUnit
            var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(from), fp_length: off_t(aligned - from))
            _ = fcntl(fd, F_PUNCHHOLE, &hole)
            head = aligned
        } else {
            while let first = chunks.first, first.offset + Int64(first.data.count) <= target { chunks.removeFirst() }
            head = chunks.first?.offset ?? end
        }
        if let keep = marks.lastIndex(where: { $0.offset <= head }), keep > 0 { marks.removeFirst(keep) }
        discontinuities.removeAll { $0 < head }
    }
}

/// Feeds a `TimeShiftStore` to libVLC through an OS pipe (`fd://N`), on its own
/// thread. Closing the write end is what ends the player's stream.
final class LivePipe: @unchecked Sendable {
    /// Keeps the read end open. Must outlive the player that was given its
    /// number: libVLC duplicates it when it gets round to opening it.
    final class ReadEnd {
        let fd: Int32
        init(fd: Int32) { self.fd = fd }
        deinit { Darwin.close(fd) }
    }

    enum End: Equatable { case discontinuity(at: Int64), over, starved }

    let readEnd: ReadEnd
    private let writeFD: Int32
    private let store: TimeShiftStore
    private let lock = NSLock()
    private var isClosed = false
    private var _end: End?
    private var _firstFed: Date?

    /// Why the player's stream ended, nil while it is being fed.
    var end: End? { lock.withLock { _end } }
    /// When the player got its first byte.
    var firstFed: Date? { lock.withLock { _firstFed } }

    init?(store: TimeShiftStore, from offset: Int64) {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return nil }
        readEnd = ReadEnd(fd: fds[0])
        writeFD = fds[1]
        self.store = store
        // Without this, writing after libVLC closed its end kills the process.
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
        _ = fcntl(writeFD, F_SETFL, O_NONBLOCK)
        let thread = Thread { self.feed(from: offset) }
        thread.name = "timeshift-pipe"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Ends the player's stream at once. Never blocks for long.
    func close() {
        lock.withLock { isClosed = true }
        store.wakeReader()
    }

    private var isOpen: Bool { lock.withLock { !isClosed } }

    private func feed(from start: Int64) {
        var offset = start
        var end: End?
        while end == nil {
            switch store.read(at: offset, isFirst: offset == start, isOpen: { isOpen }) {
            case .data(let data):
                guard write(data) else { end = .over; break }
                offset += Int64(data.count)
                lock.withLock { if _firstFed == nil { _firstFed = Date() } }
            case .discontinuity: end = .discontinuity(at: offset)
            case .over: end = .over
            case .starved: end = .starved
            }
        }
        lock.withLock { _end = end }
        Darwin.close(writeFD)
    }

    /// A paused player doesn't read, so this waits, but notices `close()`.
    private func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            var done = 0
            while done < raw.count, isOpen {
                let count = Darwin.write(writeFD, raw.baseAddress! + done, raw.count - done)
                if count > 0 {
                    done += count
                } else if errno == EAGAIN {
                    var waiting = pollfd(fd: writeFD, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&waiting, 1, 250)
                } else if errno != EINTR {
                    return false
                }
            }
            return done == raw.count
        }
    }
}
