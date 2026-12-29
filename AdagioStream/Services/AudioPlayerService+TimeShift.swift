import Accessibility
import AVFoundation
#if os(iOS)
import UIKit
#endif
@preconcurrency import VLCKitSPM

// Live-radio time shift (docs/design/time-shift-buffer.md). A station plays on
// one of two paths:
//   buffered  liveStream != nil: LiveCapture owns the connection and libVLC
//             reads what it stores through a pipe. Pausing pauses libVLC, so
//             nothing is lost; capture goes on.
//   direct    liveStream == nil: libVLC opens the URL, pausing stops it.
// On top of that radio is live, held (radioHold != nil: paused or interrupted)
// or behind live (radioDelay > 0). Decisions and copy are in TimeShift.swift.
extension AudioPlayerService {
    struct RadioHold {
        var kind: TimeShift.Hold
        let since: Date
    }

    /// A station on the buffered path.
    @MainActor
    final class LiveStream {
        let url: URL
        let bufferSeconds: TimeInterval
        let store: TimeShiftStore
        let capture: LiveCapture
        /// nil until the capture has recognised the stream.
        var pipe: LivePipe?
        var playerStarted = Date()
        /// Where the current player started reading.
        private var playerOffset: Int64 = 0
        private var framesAtStart = 0
        private var framesAtPlayerStart = 0
        /// Finished pauses, added up.
        var pauses: TimeInterval = 0

        init(url: URL, bufferSeconds: TimeInterval, store: TimeShiftStore, capture: LiveCapture) {
            self.url = url
            self.bufferSeconds = bufferSeconds
            self.store = store
            self.capture = capture
        }

        var delay: TimeInterval { TimeShift.delay(pauses: pauses) }
        var hasPlayedAudio: Bool { pipe != nil && VLCAudioCallbackBridge.totalReceivedFrames > framesAtStart }
        var playerHasPlayedAudio: Bool { pipe != nil && VLCAudioCallbackBridge.totalReceivedFrames > framesAtPlayerStart }

        /// Call once the previous player's callbacks are cut off.
        func playerStarted(_ pipe: LivePipe, at offset: Int64) {
            let frames = VLCAudioCallbackBridge.totalReceivedFrames
            if self.pipe == nil { framesAtStart = frames }
            framesAtPlayerStart = frames
            self.pipe = pipe
            playerOffset = offset
            playerStarted = Date()
        }

        /// Where to go on when the player can't be un-paused but the spot is
        /// known exactly: it never made a sound, or it stopped at a break.
        var exactOffset: Int64? {
            if !playerHasPlayedAudio { return playerOffset }
            if case .discontinuity(let offset) = pipe?.end { return offset }
            return nil
        }

        func close() {
            pipe?.close()
            capture.cancel()
            store.discard()
        }
    }

    /// How far behind live the listener is, 0 when live.
    internal var radioDelay: TimeInterval { liveStream?.delay ?? 0 }

    // MARK: - Starting a station

    /// Whether our own capture should open this station.
    internal func usesBufferedPath(_ url: URL) -> Bool {
        #if os(tvOS)
        // The tvOS player has no LIVE control, so radio there pauses plainly.
        return false
        #else
        return savesAudioWhenPaused && HTTPStream.isHTTP(url) && !directStations.contains(url)
        #endif
    }

    /// From disk while there is no view model (CarPlay can launch the app
    /// without one) or it hasn't loaded yet.
    private var savesAudioWhenPaused: Bool {
        if let settingsViewModel, settingsViewModel.hasLoadedSettings { return settingsViewModel.settings.saveAudioWhenPaused }
        let saved: AppSettings? = PersistenceService.shared.loadNow(from: Constants.StorageKeys.settings)
        return (saved ?? .default).saveAudioWhenPaused
    }

    /// Opens the station through our capture. The player starts once the
    /// stream is recognised; until then this shows as buffering.
    internal func openBuffered(_ url: URL, bufferSeconds: TimeInterval) {
        closeLiveStream()
        retirePlayer()  // closes the old connection
        let store = TimeShiftStore(buffer: bufferSeconds)
        let id = UUID()
        let capture = LiveCapture(url: url, store: store) { [weak self] event in
            Task { @MainActor in self?.handleCapture(event, streamID: id) }
        }
        liveStream = LiveStream(url: url, bufferSeconds: bufferSeconds, store: store, capture: capture)
        liveStreamID = id
        capture.start(after: closingCapture)
        closingCapture = capture
    }

    internal func handleCapture(_ event: LiveCapture.Event, streamID: UUID) {
        guard let stream = liveStream, streamID == liveStreamID else { return }
        switch event {
        case .playable:
            if !startPipe(stream, at: 0) { playDirect(stream, reason: "no pipe") }
        case .direct(let reason):
            playDirect(stream, reason: reason)
        case .failed(let reason):
            log.log("Live capture couldn't connect (\(reason))", category: .timeShift)
            closeLiveStream()
            probeZeroByteRadio()
        case .title(let title):
            if radioHold == nil, stream.delay == 0 {
                applyStreamTitle(title)
            } else {
                lastStreamTitle = Self.splitStreamTitle(title)  // for Back to live (parity-2lq)
            }
        }
    }

    /// Hands the station to libVLC, now and for the rest of the session.
    private func playDirect(_ stream: LiveStream, reason: String) {
        log.log("Playing directly, without a time-shift buffer: \(reason)", category: .timeShift)
        directStations.insert(stream.url)
        // Without a pipe it counts as still connecting, until openDirect.
        stream.close()
        stream.pipe = nil
        VLCAudioCallbackBridge.detachPlayer()
        let id = UUID()
        liveStreamID = id  // changes when another station starts meanwhile
        stream.capture.afterClosing { [weak self] in
            Task { @MainActor in
                guard let self, self.liveStreamID == id, self.isActiveSession, self.currentChannel != nil else { return }
                self.openDirect(stream.url, bufferSeconds: stream.bufferSeconds)
            }
        }
    }

    /// Gives libVLC a fresh pipe that starts at the first whole frame from
    /// `position` in the store: stations join anywhere, and libVLC doesn't
    /// always recognise a pipe that begins in the middle of a frame.
    private func startPipe(_ stream: LiveStream, at position: Int64) -> Bool {
        let (offset, format) = stream.store.firstFrame(from: position)
        guard stream.store.canPlay(from: offset), let pipe = LivePipe(store: stream.store, from: offset),
              let url = URL(string: "fd://\(pipe.readEnd.fd)") else { return false }
        stream.pipe?.close()
        // A pipe is cached by file-caching, so this is the user's setting.
        var options = ["--file-caching=\(Int(stream.bufferSeconds * 1000))"]
        // Over HTTP libVLC goes by the content type. In a pipe it has to guess,
        // which takes longer and can fail.
        if let format { options.append("--demux=\(format.demuxer)") }
        retirePlayer(options: options)
        startPlayer(VLCMedia(url: url))
        VLCAudioCallbackBridge.ignorePlayerFlush()
        objc_setAssociatedObject(mediaPlayer, &Self.readEndKey, pipe.readEnd, .OBJC_ASSOCIATION_RETAIN)
        VLCAudioCallbackBridge.flushBuffer()  // after attaching: the old player can't add to it any more
        stream.playerStarted(pipe, at: offset)
        return true
    }

    private static var readEndKey: UInt8 = 0

    internal func closeLiveStream() {
        guard let stream = liveStream else { return }
        stream.close()
        VLCAudioCallbackBridge.detachPlayer()  // nothing of it may be heard any more
        liveStream = nil
    }

    /// Watches the buffered path from `syncState()`. Returns true when there is
    /// nothing more for syncState to look at.
    internal func superviseLiveStream() -> Bool {
        guard let stream = liveStream else { return false }
        guard let pipe = stream.pipe else {
            isBuffering = true
            isPlaying = false
            retryAfterBufferingTimeout()
            return true
        }
        let state = mediaPlayer.state
        // A fresh player also reports .stopped until it opens. syncState would
        // take that for a station that ended, and restart it live.
        if state == .stopped, Date().timeIntervalSince(stream.playerStarted) <= 2 { return true }
        if [.ended, .error, .stopped].contains(state) {
            playerRanOut(stream, pipe)
            return true
        }
        if !stream.playerHasPlayedAudio, let fed = pipe.firstFed,
           Date().timeIntervalSince(fed) > stream.bufferSeconds + Constants.TimeShift.silentStartAllowance {
            if stream.hasPlayedAudio {
                rejoinLive()  // reopened, and no sound since
            } else {
                playDirect(stream, reason: "fed but silent")
            }
            return true
        }
        if stream.delay == 0, stream.store.liveStarvations >= 2 {
            playDirect(stream, reason: "HLS ran dry twice")
            return true
        }
        return false
    }

    /// libVLC played everything the pipe gave it.
    private func playerRanOut(_ stream: LiveStream, _ pipe: LivePipe) {
        // The last of it is still on its way to the speaker.
        let unheard = Double(VLCAudioCallbackBridge.bufferedFrames) / Double(AudioOutput.sampleRate)
        if unheard > 0, AudioOutput.shared.isRunning {
            DispatchQueue.main.asyncAfter(deadline: .now() + unheard) { [weak self] in self?.syncState() }
            return
        }
        if case .discontinuity(let offset) = pipe.end, startPipe(stream, at: offset) { return }
        // libVLC gave up although our connection is fine: go on from what is
        // stored. Not again and again, though.
        if pipe.end == nil, stream.playerHasPlayedAudio, Date().timeIntervalSince(stream.playerStarted) > 10 {
            let position = Date().addingTimeInterval(-stream.pauses - stream.store.cushion)
            if startPipe(stream, at: stream.store.startOffset(at: position)) {
                log.log("The player ended by itself, reopened", category: .timeShift)
                return
            }
        }
        if stream.delay > 0 {
            rejoinLive()
        } else if !stream.hasPlayedAudio {
            playDirect(stream, reason: "ended without a sound")
        } else {
            log.log("Live capture over while live, probing", category: .timeShift)
            closeLiveStream()
            probeZeroByteRadio()
        }
    }

    // MARK: - Hold (pause / interruption)

    /// Silences radio but keeps the station loaded. With `buffering`, the
    /// broadcast is kept from here on; without, the next play is live.
    internal func holdRadio(_ kind: TimeShift.Hold, buffering: Bool) {
        guard currentChannel != nil else { return }
        cancelPendingStarts()
        if radioHold == nil {
            radioHold = RadioHold(kind: kind, since: Date())  // closes the output gate: silent now
            isActiveSession = false
            rejoiningLive = false
            stateTimer?.invalidate()
            stateTimer = nil
            endBufferingBackgroundTask()
            bankListeningTime()
            isPlaying = false
            isBuffering = false
            sxmService.stopPolling()
            if buffering, let stream = liveStream, stream.pipe != nil, stream.hasPlayedAudio {
                if stream.playerHasPlayedAudio {
                    timed("holdRadio: mediaPlayer.pause()") { mediaPlayer.pause() }
                } else {
                    // Just reopened and still silent: libVLC can't reliably
                    // pause while opening. Play starts over from the same spot.
                    stream.pipe?.close()
                    timed("holdRadio: mediaPlayer.stop()") { mediaPlayer.stop() }
                }
                stream.store.isBehind = true
                stream.store.starvationLimit = nil
            } else {
                dropHeldAudio()
            }
        } else {
            radioHold?.kind = kind
            if !buffering { dropHeldAudio() }
        }
        if liveStream != nil {
            if kind == .interrupted { beginHoldBackgroundTask() }
            startHoldTimer()
        }
        refreshTimeShiftStatus()
    }

    /// Stays paused with nothing kept: the next play is live.
    private func dropHeldAudio() {
        closeLiveStream()
        timed("holdRadio: mediaPlayer.stop()") { mediaPlayer.stop() }
        VLCAudioCallbackBridge.flushBuffer()
        holdTimer?.invalidate()
        holdTimer = nil
        endHoldBackgroundTask()
    }

    /// A start still waiting (debounce, deferred reconnect, probe) must not
    /// bring the station back under a pause.
    /// Cancels every pending start or retry and releases the reconnect guard
    /// they hold. n1y3: anything that cancels them must release it too, or a
    /// leaked guard keeps the play/pause button on Pause.
    internal func cancelPendingStarts() {
        pendingPlayWorkItem?.cancel()
        pendingPlayWorkItem = nil
        pendingPlayOwnsReconnectGuard = false
        deferredReconnectWorkItem?.cancel()
        deferredReconnectWorkItem = nil
        streamProbeTask?.cancel()
        streamProbeTask = nil
        probeStartTime = nil
        releaseReconnectGuard()
    }

    private func startHoldTimer() {
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickHold() }
        }
    }

    /// Once a second while audio is kept: advances the status line and
    /// enforces the idle limit.
    internal func tickHold(now: Date = Date()) {
        guard let hold = radioHold, let stream = liveStream else { return }
        if TimeShift.idleLimitReached(heldSince: hold.since, now: now) {
            log.log("Time-shift idle limit reached, next play is live", category: .timeShift)
            dropHeldAudio()
        } else if stream.pauses + now.timeIntervalSince(hold.since) >= Constants.TimeShift.minDuration, !stream.store.keep() {
            dropHeldAudio()  // no room (E17)
        } else if stream.store.snapshot.finished, savedAudio(now: now) == nil {
            dropHeldAudio()  // the capture died with nothing worth playing
        }
        refreshTimeShiftStatus(now: now)
    }

    /// What the status line offers, nil when there's nothing to speak of.
    private func savedAudio(now: Date) -> TimeInterval? {
        guard let hold = radioHold, let stream = liveStream,
              !TimeShift.idleLimitReached(heldSince: hold.since, now: now) else { return nil }
        return TimeShift.saved(pauses: stream.pauses, heldSince: hold.since, edge: stream.store.edge(now: now), window: stream.store.window)
    }

    // MARK: - Behind live

    /// Continues the held station where the listener stopped, or at most two
    /// minutes back. Returns false, changing nothing, when no audio was kept
    /// and Play means live.
    ///
    /// Automatic callers must have checked that no other app, or a call, owns
    /// the audio session: see `resumeAfterInterruption`.
    internal func resumeFromBuffer() -> Bool {
        let now = Date()
        guard let channel = currentChannel, let hold = radioHold, let stream = liveStream,
              !TimeShift.idleLimitReached(heldSince: hold.since, now: now) else { return false }
        let store = stream.store
        let edge = store.edge(now: now), window = store.window
        // Not capped: on a buffer that stopped growing it says how much is used up.
        var pauses = stream.pauses + now.timeIntervalSince(hold.since)
        let plan = TimeShift.resume(
            pauses: stream.pauses, heldSince: hold.since, edge: edge, window: window, cushion: store.cushion,
            playerAlive: stream.playerHasPlayedAudio && ![.stopped, .ended, .error].contains(mediaPlayer.state))
        switch plan {
        case .unpause: break
        case .live: return false
        case .reopen(let position):
            guard startPipe(stream, at: stream.exactOffset ?? store.startOffset(at: position)) else { return false }
        case .reopenCapped(let position):
            guard startPipe(stream, at: store.startOffset(at: position)) else { return false }
            pauses = now.timeIntervalSince(edge) + window
        }

        stream.pauses = pauses
        let delay = stream.delay
        store.isBehind = delay > 0
        if delay > 0 { _ = store.keep() }  // several quick pauses may add up to it
        store.starvationLimit = TimeShift.starvationLimit(delay: delay, cushion: store.cushion)
        log.log("Resuming \"\(channel.name)\" \(Int(delay))s behind live (\(plan == .unpause ? "same player" : "reopened"))", category: .timeShift)

        clearInterruptionState()
        interruptionTime = nil
        lastLoggedVLCState = nil
        lastDataFlowTime = nil
        error = nil
        listeningStartDate = now
        // Titles aren't followed while behind, so one would go stale. At live,
        // the newest the capture saw, which may have aired during the pause (parity-2lq).
        streamTitle = delay > 0 ? nil : lastStreamTitle?.title
        streamArtist = delay > 0 ? nil : lastStreamTitle?.artist
        assertSessionOwnership(context: "resumeFromBuffer")
        VLCAudioCallbackBridge.resetRenderCounters()
        isActiveSession = true
        isBuffering = plan != .unpause
        isPlaying = plan == .unpause
        mediaPlayer.play()
        endHold()  // opens the output gate
        sxmService.channelChanged(to: channel)  // song info shows what's airing (Q3)
        currentPollInterval = fastPollInterval
        startStateTimer(interval: fastPollInterval)
        refreshTimeShiftStatus(now: now)
        if delay > 0 { announce("Playing \(TimeShift.spokenStatus(.behind(delay)))") }
        return true
    }

    /// LIVE pill / CarPlay button: drop the buffer and join the broadcast.
    public func skipToLive() {
        guard isTimeShifted, let channel = currentChannel, !callHolds else { return }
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
        showToast("Back to live")
    }

    /// Shows `message` for 3 s in place of any other toast, and speaks it.
    internal func showToast(_ message: String) {
        toastWorkItem?.cancel()
        toast = message
        announce(message)
        let work = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    // MARK: - Teardown and status

    /// Forgets the buffer and every time-shift state. For a new source or stop.
    /// The caller stops the player.
    internal func discardTimeShift() {
        closeLiveStream()
        rejoiningLive = false
        endHold()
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
            status = .held(hold.kind, saved: savedAudio(now: now))
        } else {
            status = radioDelay > 0 ? .behind(radioDelay) : nil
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
        } else if !statusText.isEmpty {
            statusText = ""  // live again after a quick pause; syncState fills it in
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
        // High priority: a closing menu makes VoiceOver talk over anything less.
        var announcement = AttributedString(message)
        announcement.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(announcement).post()
        #endif
    }

    /// An interruption stops the render engine, so nothing keeps a backgrounded
    /// app running; this buys the capture the time iOS allows (about 30 s).
    /// A user pause doesn't need it: the engine keeps rendering silence.
    internal func beginHoldBackgroundTask() {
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
