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
            bookPosition: { [unowned self] in sleepBookPosition },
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
            var place = position
            // Far past it, the end was the wrong one, and would lose the place.
            if case .endOfChapter(let end) = fired, position < end + 5 { place = end }
            holdForSleep(at: place, end: session.currentFile.endOffset)
        } else if case .library = playbackSource {
            holdForSleep(at: NowPlayingInfoBuilder.elapsedSeconds(vlcTimeMs: mediaPlayer.time.intValue), end: trackDuration)
        }
        pause(bufferingRadio: false)
    }

    private func holdForSleep(at position: Double, end: Double?) {
        guard let source = playbackSource else { return }
        let atEnd = end.map { position >= $0 - SleepTimer.endTolerance } ?? false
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

    /// Called when libVLC has played an on-demand item to its end. True: the
    /// timer pauses here, or is about to, and nothing next may be opened.
    internal func sleepTimerTakesEndOfItem() -> Bool {
        let unheard = Double(VLCAudioCallbackBridge.bufferedFrames) / Double(AudioOutput.sampleRate)
        let timer = sleepTimer.timer
        if case .radio = playbackSource { return false }  // nothing would follow
        switch timer {
        case .off: return false
        case .countdown(let remaining, _):
            // It would run out in the last of this sound. Already faded: pause now.
            guard remaining <= unheard else { return false }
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
        guard timer.isEndOfItem, unheard > 0, AudioOutput.shared.isRunning else {
            pauseAtEndOfItem()
            return true
        }
        // The last of it is still on its way to the speaker.
        DispatchQueue.main.asyncAfter(deadline: .now() + unheard) { [weak self, mediaPlayer] in
            guard let self, isActiveSession, self.mediaPlayer === mediaPlayer else { return }
            // Turned off in that last second: go on as if it had never been set.
            if sleepTimer.timer == timer { pauseAtEndOfItem() } else { goOnAfterEndOfItem() }
        }
        return true
    }

    private func pauseAtEndOfItem() {
        let end = audiobookSession?.currentFile.endOffset ?? trackDuration ?? trackElapsed
        holdForSleep(at: end, end: end)
        log.log("Sleep timer: paused at the end of the item", category: .player)
        pause(bufferingRadio: false)
        sleepTimer.finishAtEndOfItem()
    }

    private func goOnAfterEndOfItem() {
        if audiobookSession != nil { audiobookFileEnded() } else { advance() }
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
        goOnAfterEndOfItem()
        return true
    }
}
