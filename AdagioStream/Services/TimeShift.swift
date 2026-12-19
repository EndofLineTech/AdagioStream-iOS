import Foundation

/// Pure decisions and copy for the live-radio time-shift buffer
/// (docs/design/time-shift-buffer.md). No player, network or clock access;
/// callers pass `now`.
///
/// Delay is how long the listener has paused this station, so ordinary live
/// listening is 0 although what is heard is always `cushion` old.
enum TimeShift {
    /// Why radio isn't producing sound right now although a station is loaded.
    enum Hold: Equatable { case paused, interrupted }

    /// What the status line says. nil (live) keeps the existing live text.
    enum Status: Equatable {
        /// `saved` is nil when there is no usable buffer.
        case held(Hold, saved: TimeInterval?)
        case behind(TimeInterval)
    }

    // MARK: Delay

    /// Delay after pauses adding up to `pauses`. Below the minimum it is live,
    /// so a quick pause doesn't flash the LIVE button (E18).
    static func delay(pauses: TimeInterval) -> TimeInterval {
        pauses < Constants.TimeShift.minDuration ? 0 : min(pauses, Constants.TimeShift.maxDuration)
    }

    /// Audio waiting for Play, nil when too little to speak of (E4).
    /// - Parameters:
    ///   - pauses: earlier pauses, added up.
    ///   - heldSince: when this pause began.
    ///   - edge: when the newest stored audio went out. Before `heldSince` when
    ///     the capture died earlier, so part of `pauses` has been used up.
    ///   - window: how far back from the edge the store reaches.
    static func saved(pauses: TimeInterval, heldSince: Date, edge: Date, window: TimeInterval = Constants.TimeShift.maxDuration) -> TimeInterval? {
        let saved = min(pauses + edge.timeIntervalSince(heldSince), window)
        return saved < Constants.TimeShift.minDuration ? nil : saved
    }

    static func idleLimitReached(heldSince: Date, now: Date) -> Bool {
        now.timeIntervalSince(heldSince) >= Constants.TimeShift.idleLimit
    }

    // MARK: Play after a pause

    enum Resume: Equatable {
        /// The player still holds the very next sample.
        case unpause
        /// The player is gone: start a new one where the listener stopped,
        /// about here by arrival time.
        case reopen(at: Date)
        /// Paused past the window: start a new one at the oldest audio allowed.
        case reopenCapped(at: Date)
        /// The window is too short to be of use.
        case live
    }

    static func resume(pauses: TimeInterval, heldSince: Date, edge: Date, window: TimeInterval = Constants.TimeShift.maxDuration,
                       cushion: TimeInterval, playerAlive: Bool) -> Resume {
        if pauses + edge.timeIntervalSince(heldSince) > window {
            return window < Constants.TimeShift.minDuration ? .live : .reopenCapped(at: edge.addingTimeInterval(-window - cushion))
        }
        return playerAlive ? .unpause : .reopen(at: heldSince.addingTimeInterval(-pauses - cushion))
    }

    // MARK: Drops

    static func stallLimit(segmentTarget: TimeInterval?) -> TimeInterval {
        segmentTarget.map { $0 * 3 } ?? Constants.TimeShift.stallLimit
    }

    /// How long without data until a player that is behind would fall silent.
    /// nil while live, where a stall only rebuffers.
    static func starvationLimit(delay: TimeInterval, cushion: TimeInterval) -> TimeInterval? {
        delay > 0 ? max(delay + cushion, 10) : nil
    }

    /// Wait before a dropped capture reconnects; nil = it's over. One retry per
    /// drop: a retry that went on to receive real audio earns the next drop its
    /// own.
    /// - Parameter behind: paused, interrupted or behind live.
    static func retryDelay(behind: Bool, connectedFor: TimeInterval, receivedSinceRetry: Int64?) -> TimeInterval? {
        if let receivedSinceRetry, receivedSinceRetry < Constants.TimeShift.minRetryBytes { return nil }
        // At once while live, as libVLC does. Not in a tight loop, though, with
        // a server that keeps hanging up.
        let wait = Constants.TimeShift.retryDelay
        return behind || connectedFor < wait ? wait : 0
    }

    // MARK: Setting (Advanced)

    /// Product owner wording. The only place it lives.
    enum SettingCopy {
        static let title = "Save audio when paused"
        static let description = "Keeps up to 2 minutes of live radio when you pause, so you can pick up where you left off. Turn this off if a station won't play."
    }

    // MARK: Copy (spec §7, exact)

    static func statusLine(_ status: Status) -> String {
        switch status {
        case .held(_, saved: nil): return "Paused"
        case .held(.paused, let saved?): return "Paused \u{00B7} \(clock(saved)) saved"
        case .held(.interrupted, let saved?): return "Interrupted \u{00B7} \(clock(saved)) saved"
        case .behind(let delay): return "\(clock(delay)) behind live"
        }
    }

    /// Screen-reader form. A growing buffer is rounded down to 5 s so the
    /// value changes at most every 5 s (spec §9).
    static func spokenStatus(_ status: Status) -> String {
        switch status {
        case .held(_, saved: nil): return "Paused"
        case .held(let hold, let saved?):
            return "\(hold == .paused ? "Paused" : "Interrupted"), \(spokenDuration(coarse(saved))) saved"
        case .behind(let delay): return "\(spokenDuration(delay)) behind live"
        }
    }

    /// The same status with a growing buffer rounded down to 5 s.
    static func coarse(_ status: Status) -> Status {
        guard case .held(let hold, let saved?) = status else { return status }
        return .held(hold, saved: coarse(saved))
    }

    private static func coarse(_ seconds: TimeInterval) -> TimeInterval {
        (seconds / 5).rounded(.down) * 5
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func spokenDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds), minutes = total / 60, rest = total % 60
        var parts: [String] = []
        if minutes > 0 { parts.append("\(minutes) minute\(minutes == 1 ? "" : "s")") }
        if rest > 0 || minutes == 0 { parts.append("\(rest) second\(rest == 1 ? "" : "s")") }
        return parts.joined(separator: " ")
    }
}
