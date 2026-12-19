import Foundation

/// Pure decisions and copy for the live-radio time-shift buffer
/// (docs/design/time-shift-buffer.md). No player, network or clock access;
/// callers pass `now`.
///
/// Positions are broadcast times: "the audio that went out at 10:00:00".
/// Delay is `now - position`.
enum TimeShift {
    /// Why radio isn't producing sound right now although a station is loaded.
    enum Hold: Equatable { case paused, interrupted }

    /// What the status line says. nil (live) keeps the existing live text.
    enum Status: Equatable {
        /// `saved` is nil when there is no usable buffer.
        case held(Hold, saved: TimeInterval?)
        case behind(TimeInterval)
    }

    // MARK: Window and delay

    /// Where playback resumes: where the listener stopped, or the oldest audio
    /// still inside the rolling window. `edge` is the newest audio available:
    /// `now` while capturing, the last captured moment once the buffer froze.
    static func resumePosition(stoppedAt: Date, edge: Date) -> Date {
        max(stoppedAt, edge.addingTimeInterval(-Constants.TimeShift.maxDuration))
    }

    /// Seconds between `position` and `edge`, always within 0...maxDuration.
    static func delay(from position: Date, to edge: Date) -> TimeInterval {
        min(max(edge.timeIntervalSince(position), 0), Constants.TimeShift.maxDuration)
    }

    /// Below this, Play goes live and no LIVE pill shows (E4, E18).
    static func isUsable(saved: TimeInterval, bytes: Int64) -> Bool {
        saved >= Constants.TimeShift.minDuration && bytes >= Constants.TimeShift.minBytes
    }

    static func idleLimitReached(heldSince: Date, now: Date) -> Bool {
        now.timeIntervalSince(heldSince) >= Constants.TimeShift.idleLimit
    }

    /// Seconds of buffer audio heard so far. VLC's own clock excludes its
    /// start-up time, so trust it when it is plausible (slightly behind the
    /// wall clock) and fall back to the wall clock otherwise.
    static func heardDuration(vlcTimeMs: Int32, wallClock: TimeInterval) -> TimeInterval {
        let played = TimeInterval(vlcTimeMs) / 1000
        return played > 0 && played <= wallClock && wallClock - played < 10 ? played : max(wallClock, 0)
    }

    // MARK: Formats

    /// Only self-synchronising streams (MP3, AAC/ADTS, MPEG-TS) can be cut at
    /// an arbitrary byte and still play. Playlists (HLS, PLS) carry no audio,
    /// and container formats need a header the rolling window would drop.
    static func canBuffer(mimeType: String?, firstBytes: Data) -> Bool {
        let mime = mimeType?.lowercased() ?? ""
        let refused = ["mpegurl", "scpls", "dash+xml", "ogg", "opus", "flac", "mp4", "m4a", "webm", "matroska", "wav", "text/", "json"]
        if refused.contains(where: mime.contains) { return false }
        let head = [UInt8](firstBytes.prefix(12))
        let magics = ["#EXT", "[pla", "OggS", "fLaC", "RIFF", "FLV", "<", "\u{1A}E"].map { Array($0.utf8) }
        if magics.contains(where: head.starts(with:)) { return false }
        return !(head.count >= 8 && Array(head[4..<8]) == Array("ftyp".utf8))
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
