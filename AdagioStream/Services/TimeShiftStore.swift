import Foundation

/// Rolling on-disk window of a raw live stream: the capture appends, VLC reads
/// through `TimeShiftInputStream`.
///
/// One append-only file whose head is punched out as it ages, so byte offsets
/// never move and a reader needs no segment bookkeeping. The file is unlinked
/// as soon as it is open: the space is released when the last reference goes
/// away, including on a crash or force-quit, and nothing is left to sweep up.
///
/// `@unchecked Sendable`: every mutable field is guarded by `condition`.
final class TimeShiftStore: @unchecked Sendable {
    private let condition = NSCondition()
    private let fd: Int32
    /// "At `time`, everything before `offset` had arrived." Ascending. Audio
    /// that arrives in a burst is spread over the gap until the next burst.
    private var marks: [(time: Date, offset: Int64)]
    private var head: Int64 = 0
    private var end: Int64 = 0
    private var lastArrival: Date
    private var finished = false
    /// Next byte VLC will read; the head never passes it.
    private var readOffset: Int64?

    /// Punch holes in batches. A multiple of the APFS block size.
    private static let trimUnit: Int64 = 65_536

    /// - Parameter start: broadcast time the first captured byte stands for.
    init?(start: Date, directory: URL = FileManager.default.temporaryDirectory) {
        let path = directory.appendingPathComponent("timeshift-\(UUID().uuidString)").path
        fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return nil }
        unlink(path)
        marks = [(start, 0)]
        lastArrival = start
    }

    deinit { close(fd) }

    struct Snapshot {
        let bytes: Int64
        let lastArrival: Date
        let finished: Bool
    }

    var snapshot: Snapshot {
        condition.withLock { Snapshot(bytes: end - head, lastArrival: lastArrival, finished: finished) }
    }

    /// Bytes still occupying disk, for tests.
    var allocatedBytes: Int64 {
        var info = stat()
        return fstat(fd, &info) == 0 ? Int64(info.st_blocks) * 512 : -1
    }

    /// Returns false when the window can't take more: disk full, already
    /// finished, or a hole in the broadcast (the app was suspended) that the
    /// timeline can't represent. The caller then stops capturing.
    func append(_ data: Data, at now: Date) -> Bool {
        condition.withLock {
            defer { condition.broadcast() }
            guard !finished else { return false }
            if end > 0, now.timeIntervalSince(lastArrival) > Constants.TimeShift.maxGap {
                finished = true
                return false
            }
            let written = data.withUnsafeBytes { raw -> Bool in
                var done = 0
                while done < raw.count {
                    let count = pwrite(fd, raw.baseAddress! + done, raw.count - done, off_t(end) + off_t(done))
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { return false }
                    done += count
                }
                return true
            }
            guard written else {
                finished = true
                return false
            }
            if let last = marks.last, now.timeIntervalSince(last.time) >= 0.25 { marks.append((now, end)) }
            end += Int64(data.count)
            lastArrival = now
            trim(now: now)
            return true
        }
    }

    /// No more data will come: readers drain what is left, then see EOF.
    func finish() {
        condition.withLock {
            finished = true
            condition.broadcast()
        }
    }

    /// Opens the window at `position`. nil when nothing is left to play there.
    func makeStream(from position: Date) -> TimeShiftInputStream? {
        condition.withLock {
            let start = max(offset(at: position), head)
            guard start < end else { return nil }
            readOffset = start
            return TimeShiftInputStream(store: self)
        }
    }

    /// Byte offset of `position`, interpolated between arrivals.
    func byteOffset(at position: Date) -> Int64 { condition.withLock { offset(at: position) } }

    // MARK: Reader side (VLC's input thread)

    /// Blocks at the live edge. 0 = EOF: the capture is over, the reader was
    /// closed, or nothing arrived for `maxStarvation` (no silent waiting, E5).
    fileprivate func read(into buffer: UnsafeMutablePointer<UInt8>, count: Int, isOpen: () -> Bool) -> Int {
        condition.withLock {
            let deadline = Date().addingTimeInterval(Constants.TimeShift.maxStarvation)
            while isOpen(), let from = readOffset {
                if from < end {
                    let count = pread(fd, buffer, min(count, Int(end - from)), off_t(from))
                    guard count > 0 else { return count }
                    readOffset = from + Int64(count)
                    return count
                }
                if finished || !condition.wait(until: deadline) { return 0 }
            }
            return 0
        }
    }

    /// `markClosed` returns false when the reader was already closed, so a late
    /// second close can't detach a newer reader.
    fileprivate func closeReader(_ markClosed: () -> Bool) {
        condition.withLock {
            guard markClosed() else { return }
            readOffset = nil
            condition.broadcast()
        }
    }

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

    private func trim(now: Date) {
        // Slack past the 120 s window: a reader at the full delay trails the
        // nominal position by the server's connect burst and VLC's own cache.
        let cutoff = now.addingTimeInterval(-(Constants.TimeShift.maxDuration + 15))
        let target = min(offset(at: cutoff), readOffset ?? .max) / Self.trimUnit * Self.trimUnit
        guard target > head else { return }
        var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(head), fp_length: off_t(target - head))
        _ = fcntl(fd, F_PUNCHHOLE, &hole)
        head = target
        if let keep = marks.lastIndex(where: { $0.time <= cutoff }), keep > 0 { marks.removeFirst(keep) }
    }
}

/// Feeds a `TimeShiftStore` to `VLCMedia(stream:)`, which calls only open,
/// read, close, streamStatus and setProperty (to seek; a live window can't).
final class TimeShiftInputStream: InputStream, @unchecked Sendable {
    private let store: TimeShiftStore
    private var status: Stream.Status = .notOpen
    private var closed = false

    fileprivate init(store: TimeShiftStore) {
        self.store = store
        super.init(data: Data())
    }

    override var streamStatus: Stream.Status { status }
    override var streamError: Error? { nil }
    override var hasBytesAvailable: Bool { true }
    override func open() { status = .open }
    /// Also unblocks a read in progress, so VLC's stop() can't hang on it.
    override func close() {
        store.closeReader {
            defer { closed = true }
            return !closed
        }
        status = .closed
    }
    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        store.read(into: buffer, count: len) { !closed }
    }
    override func getBuffer(_ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, length len: UnsafeMutablePointer<Int>) -> Bool { false }
    override func property(forKey key: Stream.PropertyKey) -> Any? { nil }
    override func setProperty(_ property: Any?, forKey key: Stream.PropertyKey) -> Bool { false }
}
