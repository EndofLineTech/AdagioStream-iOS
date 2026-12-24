import Foundation
@testable import AdagioStream

/// Stands in for the audio hardware: takes samples out of the ring in real time
/// and keeps what would have been heard, without the silence.
final class TestSpeaker: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var isOpen = true
    private var allowedFrames: Int?
    private var _lastSound: Date?

    /// Left channel, 48 kHz.
    var heard: [Float] { lock.withLock { samples } }
    var seconds: Double { Double(lock.withLock { samples.count }) / 48_000 }
    /// Seconds it may still take out, nil for no end. After those it takes
    /// nothing, as if the hardware had stopped: the sleep timer's clock, the
    /// sound heard, stands still however long the machine takes.
    var allowance: Double? {
        get { lock.withLock { allowedFrames.map { Double($0) / 48_000 } } }
        set { lock.withLock { allowedFrames = newValue.map { max(0, Int($0 * 48_000)) } } }
    }
    /// When the last sample came out.
    var lastSound: Date? { lock.withLock { _lastSound } }

    init() {
        let thread = Thread { [self] in
            var left = [Float](repeating: 0, count: 4800), right = left
            let start = Date()
            var due = 0
            while lock.withLock({ isOpen }) {
                let now = Int(Date().timeIntervalSince(start) * 48_000)
                let wanted = min(now - due, left.count)
                // Behind after a hang: it catches up, so `seconds` stays true. Time
                // held back by `allowance` is skipped, not caught up.
                due += wanted
                // Pulled and kept under one lock: a clear() can't fall between the two
                // and leave audio pulled before it counted as heard after it.
                lock.withLock {
                    let got = VLCAudioCallbackBridge.pullFrames(intoLeft: &left, right: &right, maxFrames: min(wanted, allowedFrames ?? wanted))
                    allowedFrames? -= got
                    if got > 0 {
                        samples.append(contentsOf: left.prefix(got))
                        _lastSound = Date()
                    }
                }
                usleep(10_000)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func clear() { lock.withLock { samples = [] } }
    func close() { lock.withLock { isOpen = false } }
}
