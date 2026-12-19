import Combine
import Foundation

/// The app's one sleep timer, for every kind of content (docs/design/sleep-timer.md).
/// The decisions and the copy are pure and live here; `SleepTimerRunner` drives
/// them for `AudioPlayerService`.
public enum SleepTimer: Equatable {
    case off
    /// Pauses after `remaining` more seconds of sound; `minutes` is the chosen option.
    case countdown(remaining: TimeInterval, minutes: Int)
    /// Pauses once the book-global position reaches `end`.
    case endOfChapter(end: Double)
    case endOfEpisode
    case endOfTrack

    static let minuteOptions = [5, 10, 15, 30, 45, 60]
    static let fadeDuration: TimeInterval = 10
    /// File lengths and chapter marks disagree a little, and a player can't be
    /// reopened in the last moment of a file: this close to its end is its end.
    static let endTolerance: TimeInterval = 1

    static func minutes(_ minutes: Int) -> SleepTimer {
        .countdown(remaining: TimeInterval(minutes * 60), minutes: minutes)
    }

    var isEndOfItem: Bool {
        switch self {
        case .off, .countdown: return false
        case .endOfChapter, .endOfEpisode, .endOfTrack: return true
        }
    }

    /// The timer after `heard` more seconds of sound. `.off` means "pause now".
    /// Episodes and tracks end with the player's own end event instead.
    func advanced(by heard: TimeInterval, position: Double?) -> SleepTimer {
        guard heard > 0 else { return self }
        switch self {
        case .countdown(let remaining, let minutes):
            return remaining > heard ? .countdown(remaining: remaining - heard, minutes: minutes) : .off
        case .endOfChapter(let end):
            return (position ?? -.infinity) >= end ? .off : self
        case .off, .endOfEpisode, .endOfTrack:
            return self
        }
    }

    /// The app's own volume: 1, then a straight line down over the last 10 s.
    var gain: Float {
        guard case .countdown(let remaining, _) = self else { return 1 }
        return Float(min(1, remaining / Self.fadeDuration))
    }

    /// What an end-of-item timer is about. Another value means the listener
    /// moved on to something else (S3).
    static func itemKey(_ source: PlaybackSource) -> String {
        switch source {
        case .radio(let channel): return "radio \(channel.id)"
        case .library(let queue, let index): return "track \(queue.indices.contains(index) ? queue[index].id : "")"
        case .audiobook(let book): return "book \(book.libraryItemId) \(book.id)"
        }
    }

    // MARK: Copy (spec §7 and §9, exact)

    /// The pill. A countdown is rounded up to whole seconds.
    var label: String {
        switch self {
        case .off: return "Sleep timer"
        case .countdown(let remaining, _):
            let total = Int(remaining.rounded(.up)), hours = total / 3600, minutes = total / 60 % 60
            return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, total % 60)
                : String(format: "%d:%02d", minutes, total % 60)
        case .endOfChapter: return "End of chapter"
        case .endOfEpisode: return "End of episode"
        case .endOfTrack: return "End of track"
        }
    }

    /// The pill for VoiceOver: minutes, rounded up, so it doesn't change every second.
    var spokenLabel: String {
        switch self {
        case .off: return "Sleep timer, off"
        case .countdown(let remaining, _):
            if remaining < 60 { return "Sleep timer, less than a minute remaining" }
            let minutes = Int((remaining / 60).rounded(.up))
            return "Sleep timer, \(minutes) minute\(minutes == 1 ? "" : "s") remaining"
        case .endOfChapter: return "Sleep timer, end of chapter"
        case .endOfEpisode: return "Sleep timer, end of episode"
        case .endOfTrack: return "Sleep timer, end of track"
        }
    }

    /// The toast for the option the listener has just chosen.
    var confirmation: String {
        switch self {
        case .off: return "Sleep timer off"
        case .countdown(_, let minutes): return "Sleep timer set for \(minutes) minutes"
        case .endOfChapter: return "Playback will pause at the end of this chapter"
        case .endOfEpisode: return "Playback will pause at the end of this episode"
        case .endOfTrack: return "Playback will pause at the end of this track"
        }
    }
}

/// Runs `SleepTimer` against the player. Its clock is the sound that has come
/// out: pausing, a call, buffering, and the app or the phone being asleep all
/// stop it without anyone having to notice, and no late tick can skip ahead.
@MainActor
public final class SleepTimerRunner: ObservableObject {
    struct Player {
        /// Seconds of sound so far. Only ever grows.
        var heard: () -> TimeInterval
        /// Book-global position, nil when unknown.
        var bookPosition: () -> Double?
        /// The system volume, and the output it belongs to.
        var systemVolume: () -> (output: String, level: Float)
        var setGain: (Float) -> Void
        /// Called with the timer that has run out.
        var pause: (SleepTimer) -> Void
        var toast: (String) -> Void
    }

    /// For views: a countdown changes here once a second, not on every tick.
    @Published public private(set) var shown: SleepTimer = .off
    private(set) var timer: SleepTimer = .off {
        didSet {
            var rounded = timer
            if case .countdown(let remaining, let minutes) = timer {
                rounded = .countdown(remaining: remaining.rounded(.up), minutes: minutes)
            }
            if shown != rounded { shown = rounded }
        }
    }

    private let player: Player
    private var loop: Task<Void, Never>?
    private var lastHeard: TimeInterval = 0
    /// What is loaded, nil when stopped.
    private var itemKey: String?
    private var isActive = false
    /// The system volume at the last step of the fade. Any other value on the
    /// same output is the listener's own doing, and ends the fade (S20).
    private var fadeVolume: (output: String, level: Float)?
    private var isFadeAborted = false
    /// Until then the player may still report the position from before a seek.
    private var seekSettledAt: TimeInterval = 0

    init(player: Player) { self.player = player }

    /// The listener chose `option` from the menu.
    func choose(_ option: SleepTimer) {
        guard itemKey != nil else { return }
        loop?.cancel()
        lastHeard = player.heard()
        seekSettledAt = 0
        fadeVolume = nil
        isFadeAborted = false
        timer = option
        updateGain()
        player.toast(option.confirmation)
        guard option != .off else { return }
        // Runs as long as the app does, so as long as there is sound.
        loop = Task { [weak self] in
            while let interval = self?.interval {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1e9))
                if Task.isCancelled { return }
                self?.tick()
            }
        }
    }

    /// nil when off.
    private var interval: TimeInterval? {
        switch timer {
        case .off: return nil
        case .countdown(let remaining, _): return remaining > SleepTimer.fadeDuration + 1 ? 0.5 : 0.1
        case .endOfChapter: return 0.2
        case .endOfEpisode, .endOfTrack: return 1
        }
    }

    func tick() {
        let heard = player.heard()
        let before = timer
        let after = before.advanced(by: heard - lastHeard, position: heard < seekSettledAt ? nil : player.bookPosition())
        lastHeard = heard
        guard after != before else { return }
        if after == .off {
            player.pause(before)  // first, or the last of the sound would be loud
            timer = .off
        } else {
            timer = after
            updateGain()
        }
    }

    /// Whether playback is wanted. The volume is only ever raised while it is,
    /// or a player on its way out could be heard at full volume again.
    func playbackChanged(isActive: Bool) {
        self.isActive = isActive
        updateGain()
    }

    private func updateGain() {
        guard isActive else { return }
        let gain = timer.gain
        if gain < 1 {
            let now = player.systemVolume()
            if let last = fadeVolume, last.output == now.output, last.level != now.level { isFadeAborted = true }
            fadeVolume = now
        }
        player.setGain(isFadeAborted ? 1 : gain)
    }

    /// Something was loaded. A countdown is about the listener and goes on.
    func itemChanged(to source: PlaybackSource) {
        let key = SleepTimer.itemKey(source)
        guard key != itemKey else { return }
        itemKey = key
        if timer.isEndOfItem { turnOff() }
        if case .radio = source, timer.gain < 1 {
            // Only the listener changes stations, so is awake. The old one has
            // been cut off. A track or episode may have followed by itself.
            isFadeAborted = true
            updateGain()
        }
    }

    /// Nothing is loaded any more, and nothing is waiting to come back.
    func playbackStopped() {
        itemKey = nil
        timer = .off
    }

    /// The listener moved within the book, to a chapter ending at `end`, or
    /// outside every chapter (S4, S5).
    func retargetChapter(end: Double?) {
        guard case .endOfChapter = timer else { return }
        guard let end else { return turnOff() }
        seekSettledAt = player.heard() + 1.5
        timer = .endOfChapter(end: end)
    }

    /// The item ended by itself where the timer has to pause.
    func finishAtEndOfItem() { timer = .off }

    private func turnOff() {
        timer = .off
        player.toast("Sleep timer turned off")
    }
}
