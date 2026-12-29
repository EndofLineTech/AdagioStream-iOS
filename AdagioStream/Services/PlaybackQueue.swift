import Foundation

/// beads_mobilemusic-aqz.4: owns the library queue's navigation state —
/// current index, shuffle order + cursor, repeat/shuffle modes, the queue-level
/// display artist and the NavidromeAPI the queue was started with — and the
/// pure next/previous/auto-advance/jump/move math over it (d6q.1 / d6q.4).
///
/// The tracks themselves stay in `PlaybackSource.library(queue:index:)`, the
/// single authoritative "what is playing" value every view/CarPlay/now-playing
/// consumer reads; callers pass `count` / the playing index in. Starting and
/// stopping VLC, now-playing, session and interruption handling stay in
/// AudioPlayerService: it asks this type "what's next" and then acts.
///
/// A value type so AudioPlayerService can hold it in one `@Published` property:
/// any mutating call publishes, even a no-op (e.g. `next()` returning nil at
/// queue end). shuffleOrder, shufflePosition, api and displayArtistName now
/// publish where they previously didn't; the extra view invalidation is harmless.
struct PlaybackQueue {
    /// See `AudioPlayerService.repeatMode`. User preference; survives `clear()`.
    var repeatMode: RepeatMode = .off
    /// See `AudioPlayerService.shuffleEnabled`. Setting it directly does not
    /// touch the order (matches `applyQueuePreferences`); use `toggleShuffle`.
    var shuffleEnabled: Bool = false

    /// Canonical index of the playing track; nil when no library queue is loaded.
    private(set) var currentIndex: Int?
    /// Permutation of canonical indices; empty when shuffle is off.
    /// Invariant while shuffle is on: `shuffleOrder[shufflePosition] == currentIndex`.
    private(set) var shuffleOrder: [Int] = []
    /// Cursor into `shuffleOrder`. Undefined when shuffle is off.
    private(set) var shufflePosition: Int = 0
    /// Queue-level artist fallback (e.g. album artist) carried across next/previous.
    private(set) var displayArtistName: String?
    /// API the queue was loaded with; nil = no library queue loaded. Same
    /// lifetime as `currentIndex` (set by `load`, wiped by `clear`).
    private(set) var api: NavidromeAPI?

    // MARK: - Lifecycle

    /// Loads queue-level state for a queue of `count` tracks playing `index`.
    ///
    /// No saved order → a fresh one with `index` pinned first. Long-interruption
    /// resume (beads_mobilemusic-lir) passes the pre-stop order/cursor; one that
    /// no longer fits this queue/index (or shuffle toggled since) falls back to
    /// the fresh-order rule.
    mutating func load(
        count: Int,
        index: Int,
        displayArtistName: String?,
        api: NavidromeAPI,
        shuffleOrder savedOrder: [Int] = [],
        shufflePosition savedPosition: Int = 0
    ) {
        self.displayArtistName = displayArtistName
        self.api = api
        currentIndex = index
        if !shuffleEnabled {
            shuffleOrder = []
            shufflePosition = 0
        } else if savedOrder.count == count,
                  savedOrder.indices.contains(savedPosition),
                  savedOrder[savedPosition] == index {
            shuffleOrder = savedOrder
            shufflePosition = savedPosition
        } else {
            shuffleOrder = Self.shuffleOrder(count: count, pinning: index)
            shufflePosition = 0
        }
    }

    /// Wipes queue state on stop. Repeat/shuffle preferences are kept.
    mutating func clear() {
        currentIndex = nil
        api = nil
        displayArtistName = nil
        shuffleOrder = []
        shufflePosition = 0
    }

    // MARK: - Navigation

    /// Auto-advance after a natural track end. `.one` replays `index`; `.all`
    /// and `.off` behave exactly like `next`. nil = end of queue (stop).
    mutating func advance(from index: Int, count: Int) -> Int? {
        guard repeatMode != .one else {
            currentIndex = index
            return index
        }
        return next(from: index, count: count)
    }

    /// User next. Repeat `.one` does not trap manual navigation (acts as `.off`).
    /// At the end: `.all` wraps (shuffle reshuffles the whole order, no pin);
    /// otherwise returns nil (stop) and leaves the cursor untouched.
    mutating func next(from index: Int, count: Int) -> Int? {
        if shuffleEnabled {
            if shufflePosition + 1 >= shuffleOrder.count {
                guard repeatMode == .all else { return nil }
                shuffleOrder = Self.shuffleOrder(count: count)
                shufflePosition = 0
            } else {
                shufflePosition += 1
            }
            currentIndex = shuffleOrder[shufflePosition]
            return currentIndex
        }
        let nextIndex: Int
        if index + 1 >= count {
            guard repeatMode == .all else { return nil }
            nextIndex = 0
        } else {
            nextIndex = index + 1
        }
        currentIndex = nextIndex
        return nextIndex
    }

    /// User previous. At the start: `.all` wraps to the end; otherwise the
    /// current track restarts (cursor/index stay).
    mutating func previous(from index: Int, count: Int) -> Int {
        if shuffleEnabled {
            if shufflePosition > 0 {
                shufflePosition -= 1
            } else if repeatMode == .all {
                shufflePosition = shuffleOrder.count - 1
            }
            let prevIndex = shuffleOrder[shufflePosition]
            currentIndex = prevIndex
            return prevIndex
        }
        let prevIndex: Int
        if index == 0 {
            prevIndex = repeatMode == .all ? count - 1 : 0
        } else {
            prevIndex = index - 1
        }
        currentIndex = prevIndex
        return prevIndex
    }

    /// Jump to a canonical `index` (bounds already checked by the caller).
    /// Shuffle on: move the cursor to it, or rebuild the order pinned on it if
    /// absent. Returns true when the order was rebuilt.
    @discardableResult
    mutating func jump(to index: Int, count: Int) -> Bool {
        currentIndex = index
        guard shuffleEnabled else { return false }
        if let pos = shuffleOrder.firstIndex(of: index) {
            shufflePosition = pos
            return false
        }
        shuffleOrder = Self.shuffleOrder(count: count, pinning: index)
        shufflePosition = 0
        return true
    }

    /// parity-xzb (copies Android): Up Next reorders the canonical list, which
    /// isn't the play order under shuffle, so reordering is off while shuffle is on.
    var canReorder: Bool { !shuffleEnabled }

    /// Reflects a canonical-queue move of `source` → `destination` (valid,
    /// distinct indices). Remaps the shuffle order so the cursor still points
    /// at the playing track and upcoming relative order is kept. Returns the
    /// playing track's new canonical index.
    mutating func move(from source: Int, to destination: Int, playingIndex: Int) -> Int {
        let newPlayingIndex = Self.shifted(playingIndex, from: source, to: destination)
        if shuffleEnabled && !shuffleOrder.isEmpty {
            shuffleOrder = shuffleOrder.map { Self.shifted($0, from: source, to: destination) }
        }
        currentIndex = newPlayingIndex
        return newPlayingIndex
    }

    /// Flips shuffle. On: when a library queue is playing (`playing` non-nil),
    /// builds an order pinning the playing index first. Off: clears the order;
    /// navigation resumes from `currentIndex` in canonical order.
    mutating func toggleShuffle(playing: (count: Int, index: Int)?) {
        shuffleEnabled.toggle()
        if shuffleEnabled {
            if let playing {
                shuffleOrder = Self.shuffleOrder(count: playing.count, pinning: playing.index)
                shufflePosition = 0
            }
        } else {
            shuffleOrder = []
            shufflePosition = 0
        }
    }

    // MARK: - Pure helpers

    /// Where canonical index `idx` lands after moving `source` → `destination`.
    static func shifted(_ idx: Int, from source: Int, to destination: Int) -> Int {
        if idx == source { return destination }
        if source < idx && idx <= destination { return idx - 1 }
        if destination <= idx && idx < source { return idx + 1 }
        return idx
    }

    /// Random permutation of `0..<count`; `pinned`, when given, is first.
    static func shuffleOrder(count: Int, pinning pinned: Int? = nil) -> [Int] {
        guard let pinned else { return Array(0..<count).shuffled() }
        return [pinned] + Array(0..<count).filter { $0 != pinned }.shuffled()
    }
}
