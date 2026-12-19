import AVFoundation
#if os(iOS)
import UIKit
#endif
@preconcurrency import VLCKitSPM

// Live-radio time shift (docs/design/time-shift-buffer.md). Radio is in one of
// three situations, all with `currentChannel` still loaded:
//   live         radioHold == nil, behindLive == nil
//   held         radioHold != nil: paused or interrupted, recording if it can
//   behind live  behindLive != nil: VLC plays the recording while it continues
// Decisions and copy are the pure functions in TimeShift.swift.
extension AudioPlayerService {
    struct RadioHold {
        var kind: TimeShift.Hold
        /// When sound stopped, for the idle limit.
        let since: Date
        /// Broadcast time of the next audio the listener should hear.
        let position: Date
    }

    struct BehindLive {
        let stream: TimeShiftInputStream
        let position: Date
        let startedAt: Date
        let delay: TimeInterval
    }

    // MARK: - Hold (pause / interruption)

    /// Stops radio output but keeps the station loaded. With `buffering`, the
    /// broadcast is recorded from here on; without, any buffer is dropped and
    /// the next play is live.
    internal func holdRadio(_ kind: TimeShift.Hold, buffering: Bool) {
        guard let channel = currentChannel else { return }
        if radioHold == nil {
            let now = Date()
            let wasPlaying = isActiveSession || isPlaying || isBuffering
            let position = behindLive.map {
                $0.position.addingTimeInterval(TimeShift.heardDuration(
                    vlcTimeMs: mediaPlayer.time.intValue, wallClock: now.timeIntervalSince($0.startedAt)))
            } ?? now
            let isRecording = behindLive != nil
            stopRadioOutput()
            radioHold = RadioHold(kind: kind, since: now, position: position)
            if buffering, wasPlaying, !isRecording { timeShiftBuffer.startCapture(for: channel, from: now) }
        } else {
            radioHold?.kind = kind
        }
        if !buffering { timeShiftBuffer.discard() }
        if timeShiftBuffer.store != nil {
            if kind == .interrupted { beginHoldBackgroundTask() }
            startHoldTimer()
        }
        refreshTimeShiftStatus()
    }

    private func stopRadioOutput() {
        // A start still waiting (debounce, deferred reconnect, probe) must not
        // bring the station back under a pause.
        pendingPlayWorkItem?.cancel()
        pendingPlayWorkItem = nil
        pendingPlayOwnsReconnectGuard = false
        deferredReconnectWorkItem?.cancel()
        deferredReconnectWorkItem = nil
        streamProbeTask?.cancel()
        streamProbeTask = nil
        probeStartTime = nil
        releaseReconnectGuard()

        isActiveSession = false
        rejoiningLive = false
        stateTimer?.invalidate()
        stateTimer = nil
        endBufferingBackgroundTask()
        bankListeningTime()
        behindLive?.stream.close()  // before stop(): unblocks VLC's input thread
        behindLive = nil
        timed("holdRadio: mediaPlayer.stop()") { mediaPlayer.stop() }
        // Drop anything still in the ring buffer so resuming doesn't
        // splash out the tail of pre-pause audio.
        VLCAudioCallbackBridge.flushBuffer()
        isPlaying = false
        isBuffering = false
        sxmService.stopPolling()
    }

    private func startHoldTimer() {
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickHold() }
        }
    }

    /// Once a second while a buffer is held: advances the status line and
    /// enforces the idle limit.
    internal func tickHold(now: Date = Date()) {
        guard let hold = radioHold else { return }
        if TimeShift.idleLimitReached(heldSince: hold.since, now: now) {
            log.log("Time-shift idle limit reached, next play is live", category: .timeShift)
            timeShiftBuffer.discard()
        } else if timeShiftBuffer.store?.snapshot.finished == true, usableSaved(now: now) == nil {
            timeShiftBuffer.discard()  // capture failed with nothing worth playing
        }
        if timeShiftBuffer.store == nil {
            holdTimer?.invalidate()
            holdTimer = nil
            endHoldBackgroundTask()
        }
        refreshTimeShiftStatus(now: now)
    }

    /// Seconds Play would resume from, nil if it would go live.
    private func usableSaved(now: Date) -> TimeInterval? {
        guard let hold = radioHold, let store = timeShiftBuffer.store, let edge = timeShiftBuffer.edge(now: now),
              !TimeShift.idleLimitReached(heldSince: hold.since, now: now) else { return nil }
        let saved = TimeShift.delay(from: hold.position, to: edge)
        return TimeShift.isUsable(saved: saved, bytes: store.snapshot.bytes) ? saved : nil
    }

    // MARK: - Behind live

    /// Plays the held buffer from where the listener stopped. Returns false,
    /// changing nothing, when there is no usable buffer and Play means live.
    internal func resumeFromBuffer() -> Bool {
        let now = Date()
        guard let channel = currentChannel, let hold = radioHold, usableSaved(now: now) != nil,
              let edge = timeShiftBuffer.edge(now: now) else { return false }
        let position = TimeShift.resumePosition(stoppedAt: hold.position, edge: edge)
        guard let stream = timeShiftBuffer.store?.makeStream(from: position) else { return false }
        let delay = TimeShift.delay(from: position, to: now)
        log.log("Resuming \"\(channel.name)\" \(Int(delay))s behind live", category: .timeShift)

        endHold()
        clearInterruptionState()
        interruptionTime = nil
        behindLive = BehindLive(stream: stream, position: position, startedAt: now, delay: delay)
        lastLoggedVLCState = nil
        // nil: the live-connect watchdogs don't apply to a local file.
        streamStartTime = nil
        hasReceivedData = false
        lastDataFlowTime = nil
        lastActiveDecodedAudio = 0
        lastLoggedLostAudioBuffers = 0
        lastLoggedDiscontinuity = 0
        error = nil
        isBuffering = true
        listeningStartDate = now
        // The capture carries no in-band titles, and the old one is out of date.
        streamTitle = nil
        streamArtist = nil

        assertSessionOwnership(context: "resumeFromBuffer")
        // Local data, so a short cache: with the live setting a small delay
        // would spend seconds waiting for the cache to fill.
        retirePlayer(options: ["--network-caching=1000"])
        let media = VLCMedia(stream: stream)
        media.delegate = self
        mediaPlayer.media = media
        mediaPlayer.audio?.volume = 100
        VLCAudioCallbackBridge.resetRenderCounters()
        _ = VLCAudioCallbackBridge.attachAudioCallbacks(
            to: mediaPlayer, sampleRate: AudioOutput.sampleRate, channels: AudioOutput.channelCount)
        mediaPlayer.play()
        isActiveSession = true
        sxmService.channelChanged(to: channel)  // song info shows what's airing (Q3)
        currentPollInterval = fastPollInterval
        startStateTimer(interval: fastPollInterval)
        refreshTimeShiftStatus(now: now)
        announce("Playing \(TimeShift.spokenStatus(.behind(delay)))")
        return true
    }

    /// LIVE pill / CarPlay button: drop the buffer and join the broadcast.
    public func skipToLive() {
        guard isTimeShifted, let channel = currentChannel else { return }
        log.log("skipToLive", category: .player)
        playLiveAfterTimeShift(channel, userInitiated: true)
        announce("Live")
    }

    /// The buffer ran out because the capture died (E4, E5): reconnect live and
    /// say so once audio is back.
    internal func rejoinLive() {
        guard let channel = currentChannel else { return }
        log.log("Time-shift buffer ended, rejoining live for \"\(channel.name)\"", category: .player)
        playLiveAfterTimeShift(channel, userInitiated: false)
        rejoiningLive = true
    }

    private func playLiveAfterTimeShift(_ channel: Channel, userInitiated: Bool) {
        bankListeningTime()
        discardTimeShift()
        isActiveSession = false  // or play() skips as "already active"
        play(channel: channel, userInitiated: userInitiated)
    }

    /// Called while live audio is confirmed playing.
    internal func finishRejoiningLive() {
        guard rejoiningLive else { return }
        rejoiningLive = false
        showsBackToLive = true
        announce("Back to live")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.showsBackToLive = false }
    }

    // MARK: - Teardown and status

    /// Forgets the buffer and every time-shift state. For a new source or stop.
    internal func discardTimeShift() {
        behindLive?.stream.close()
        behindLive = nil
        rejoiningLive = false
        endHold()
        timeShiftBuffer.discard()
        if isTimeShifted { isTimeShifted = false }
        if timeShiftStatus != nil {
            timeShiftStatus = nil
            statusText = ""
        }
    }

    private func endHold() {
        radioHold = nil
        holdTimer?.invalidate()
        holdTimer = nil
        endHoldBackgroundTask()
    }

    /// `statusText` for screen readers: "1 minute 20 seconds behind live".
    public var spokenStatusText: String {
        timeShiftStatus.map(TimeShift.spokenStatus) ?? statusText
    }

    internal func refreshTimeShiftStatus(now: Date = Date()) {
        let status: TimeShift.Status?
        if let hold = radioHold {
            status = .held(hold.kind, saved: usableSaved(now: now))
        } else {
            status = behindLive.map { .behind($0.delay) }
        }
        let shifted: Bool
        switch status {
        case nil, .held(_, saved: nil): shifted = false
        case .held, .behind: shifted = true
        }
        if isTimeShifted != shifted { isTimeShifted = shifted }
        if timeShiftStatus != status { timeShiftStatus = status }
        if let status {
            let text = TimeShift.statusLine(status)
            if statusText != text { statusText = text }
        }
        updateNowPlayingInfo()
    }

    /// Adds the running stretch to the listening total and stops the timer.
    internal func bankListeningTime() {
        guard let start = listeningStartDate else { return }
        accumulatedListeningTime += Date().timeIntervalSince(start)
        listeningStartDate = nil
    }

    private func announce(_ message: String) {
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: message)
        #endif
    }

    /// An interruption stops the render engine, so nothing keeps a backgrounded
    /// app running; this buys the capture the time iOS allows (about 30 s).
    /// A user pause doesn't need it: the engine keeps rendering silence.
    private func beginHoldBackgroundTask() {
        #if os(iOS)
        guard holdBackgroundTaskID == .invalid else { return }
        holdBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "TimeShiftCapture") { [weak self] in
            self?.endHoldBackgroundTask()
        }
        #endif
    }

    private func endHoldBackgroundTask() {
        #if os(iOS)
        guard holdBackgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(holdBackgroundTaskID)
        holdBackgroundTaskID = .invalid
        #endif
    }
}
