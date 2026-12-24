import Foundation
@testable import AdagioStream

/// Stands in for the audio hardware: takes samples out of the ring in real time
/// and keeps what would have been heard, without the silence.
final class TestSpeaker: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var isOpen = true
    private var _isHeld = false
    private var _lastSound: Date?

    /// Left channel, 48 kHz.
    var heard: [Float] { lock.withLock { samples } }
    var seconds: Double { Double(lock.withLock { samples.count }) / 48_000 }
    /// Takes nothing out while set, as if the hardware had stopped: the sleep
    /// timer's clock, the sound heard, stands still.
    var isHeld: Bool {
        get { lock.withLock { _isHeld } }
        set { lock.withLock { _isHeld = newValue } }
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
                due += wanted  // behind after a hang: it catches up, so `seconds` stays true
                // Pulled and kept under one lock: a clear() can't fall between the two
                // and leave audio pulled before it counted as heard after it.
                lock.withLock {
                    guard !_isHeld else { return }
                    let got = VLCAudioCallbackBridge.pullFrames(intoLeft: &left, right: &right, maxFrames: wanted)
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
