import AVFoundation
@preconcurrency import VLCKitSPM

// What the sleep timer (SleepTimer.swift) needs from the player.
extension AudioPlayerService {
    /// An on-demand item the timer paused, or that was moved while paused. Its
    /// player is gone, so this is what knows the place, however often something
    /// asks or pauses again.
    struct SleepHold {
        let itemKey: String
        /// Seconds: book-global, or in the track.
        var position: Double
        /// The item, or the book's current file, is over: the next play is
        /// what would have followed.
        var atEnd: Bool
    }

    internal func makeSleepTimer() -> SleepTimerRunner {
        SleepTimerRunner(player: .init(
            heard: { [unowned self] in soundHeard },
            bookPosition: { [unowned self] in
                settleAudiobookTarget()  // in the background the player is looked at every 10 s
                return sleepBookPosition
            },
            systemVolume: {
                let session = AVAudioSession.sharedInstance()
                return (session.currentRoute.outputs.first?.uid ?? "", session.outputVolume)
            },
            setGain: { AudioOutput.shared.gain = $0 },
            pause: { [unowned self] in sleepPause($0) },
            toast: { [unowned self] in showToast($0) }))
    }

    /// Seconds of sound that have come out since launch.
    internal var soundHeard: TimeInterval { Double(VLCAudioCallbackBridge.totalRenderedFrames) / Double(AudioOutput.sampleRate) }

    // MARK: Menu

    /// The menu's last row, nil for none. Without a `timer` it is shown, but
    /// isn't available at this position.
    var endOfItemSleepOption: (label: String, timer: SleepTimer?)? {
        switch playbackSource {
        case .library: return ("End of track", .endOfTrack)
        case .audiobook:
            guard let session = audiobookSession else { return nil }
            if case .podcast = session.kind { return ("End of episode", .endOfEpisode) }
            guard !session.timeline.chapters.isEmpty else { return nil }
            guard let position = sleepBookPosition, let end = chapterEnd(after: position) else { return ("End of chapter", nil) }
            return ("End of chapter", .endOfChapter(end: end))
        case .radio, nil: return nil  // radio has no reliable track boundary
        }
    }

    /// End of the chapter `global` is really in; `AudiobookTimeline.chapter(at:)`
    /// answers with the previous one in a gap.
    internal func chapterEnd(after global: Double) -> Double? {
        audiobookSession?.timeline.chapter(at: global).flatMap { $0.end > global ? $0.end : nil }
    }

    private var sleepBookPosition: Double? {
        guard let session = audiobookSession, case .audiobook(let book) = playbackSource, book.id == session.book.id else { return nil }
        // Paused: the player doesn't know the place.
        return isActiveSession ? audiobookCurrentGlobalTime : audiobookGlobalTime
    }

    // MARK: Firing

    /// The timer has run out: pause, so that only the listener's own play
    /// starts anything again.
    internal func sleepPause(_ fired: SleepTimer) {
        log.log("Sleep timer fired: \(fired)", category: .player)
        if let session = audiobookSession, let position = sleepBookPosition {
            var place = hasPlayerEnded ? session.currentFile.endOffset : position
            // Far past it, the end was the wrong one, and would lose the place.
            if case .endOfChapter(let end) = fired, position < end + 5 { place = end }
            holdForSleep(at: place, end: session.currentFile.endOffset)
        } else if case .library = playbackSource {
            let elapsed = NowPlayingInfoBuilder.elapsedSeconds(vlcTimeMs: mediaPlayer.time.intValue)
            holdForSleep(at: hasPlayerEnded ? trackDuration ?? elapsed : elapsed, end: trackDuration)
        }
        pause(bufferingRadio: false)
    }

    internal var isAtEndOfItem: Bool { hasPlayerEnded || audiobookSession?.hasFileEnded == true }

    /// Whatever pauses at the end: the very end can't be reopened, so Play goes
    /// on with what follows.
    internal func holdAtEndOfItem() {
        guard isAtEndOfItem, sleepHold == nil else { return }
        if let file = audiobookSession?.currentFile {
            holdForSleep(at: file.endOffset, end: file.endOffset)
        } else if case .library = playbackSource {
            let end = trackDuration ?? trackElapsed
            holdForSleep(at: end, end: end)
        }
    }

    private func holdForSleep(at position: Double, end: Double?) {
        guard let source = playbackSource else { return }
        // Further past the end, another file is being opened there.
        let atEnd = end.map { abs(position - $0) <= SleepTimer.endTolerance } ?? false
        sleepHold = SleepHold(itemKey: SleepTimer.itemKey(source), position: position, atEnd: atEnd)
        if let session = audiobookSession {
            if atEnd {
                // Where the next file starts, so the place can be reopened later too.
                sleepHold?.position = session.timeline.fileAfter(session.currentFile)?.startOffset ?? session.currentFile.endOffset
            }
            audiobookGlobalTime = sleepHold?.position ?? position
            currentChapter = session.timeline.chapter(at: audiobookGlobalTime)
        } else {
            if atEnd, let end { sleepHold?.position = end }
            trackElapsed = sleepHold?.position ?? position
        }
    }

    /// Called when an on-demand item has been heard to its end. True: the timer
    /// has paused here, and nothing next may be opened.
    internal func sleepTimerTakesEndOfItem() -> Bool {
        if case .radio = playbackSource { return false }  // nothing would follow
        switch sleepTimer.timer {
        case .off: return false
        case .countdown(let remaining, _):
            // Less than a tick left. Already faded: pause now.
            guard remaining <= 0.1 else { return false }
        case .endOfTrack:
            guard case .library = playbackSource else { return false }
        case .endOfEpisode:
            guard case .podcast = audiobookSession?.kind else { return false }
        case .endOfChapter(let end):
            guard let session = audiobookSession,
                  end <= session.currentFile.endOffset + SleepTimer.endTolerance || session.timeline.fileAfter(session.currentFile) == nil
            else { return false }
        }
        if let track = currentTrack, let api = queueAPI { fireSubmissionScrobbleIfNeeded(trackID: track.id, via: api) }
        let end = audiobookSession?.currentFile.endOffset ?? trackDuration ?? trackElapsed
        holdForSleep(at: end, end: end)
        log.log("Sleep timer: paused at the end of the item", category: .player)
        pause(bufferingRadio: false)
        sleepTimer.finishAtEndOfItem()
        return true
    }

    /// The place to show and save while the timer holds the loaded item.
    internal var sleepHoldPosition: Double? {
        guard let hold = sleepHold, let source = playbackSource, hold.itemKey == SleepTimer.itemKey(source) else { return nil }
        return hold.position
    }

    /// Play after the timer paused at the end of an item: what would have
    /// followed. False when it didn't.
    internal func resumeAfterEndOfItem() -> Bool {
        guard sleepHoldPosition != nil, sleepHold?.atEnd == true else { return false }
        if let session = audiobookSession {
            session.hasFileEnded = false  // opening what follows may have failed before
            audiobookFileEnded()
        } else {
            advance()
        }
        return true
    }
}
