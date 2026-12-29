import AVFoundation
import MediaPlayer
@preconcurrency import VLCKitSPM
#if os(iOS)
import UIKit
#endif

// beads_mobilemusic-t96.14: mechanical split of AudioPlayerService along MARK
// boundaries. Zero behavior change from the pre-split file. Audio session
// configuration, interruption/route-change handling, and the wedge watchdog.
extension AudioPlayerService {
    // MARK: - Wedge Watchdog

    /// Started when `isActiveSession` flips true (intended playback begins)
    /// and stopped when it flips false, so the timer isn't armed for the
    /// process lifetime — see the `isActiveSession` didSet.
    internal func startWedgeWatchdog() {
        wedgeWatchdogTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkAudioHealth() }
        }
        timer.tolerance = 1.0
        wedgeWatchdogTimer = timer
    }

    internal func stopWedgeWatchdog() {
        wedgeWatchdogTimer?.invalidate()
        wedgeWatchdogTimer = nil
        wedgeSuspectSince = nil
    }

    /// Diagnostic-only health probe. Detects the silent wedge: we believe audio
    /// is playing, but the render pipeline isn't draining (engine dead or render
    /// thread frozen). Logs a full snapshot after the condition persists across
    /// two ticks so transient buffering gaps don't trip it.
    private func checkAudioHealth() {
        let renderNow = VLCAudioCallbackBridge.renderCallCount
        let playNow = VLCAudioCallbackBridge.playCallbackCount

        // Only meaningful while we believe a stream is actively playing.
        guard isActiveSession, let channel = currentChannel,
              mediaPlayer.isPlaying || mediaPlayer.state == .buffering else {
            wedgeSuspectSince = nil
            lastRenderCallSample = renderNow
            lastPlayCallbackSample = playNow
            return
        }

        let engineRunning = AudioOutput.shared.isRunning
        let rendersAdvancing = renderNow != lastRenderCallSample
        lastRenderCallSample = renderNow
        let producing = playNow != lastPlayCallbackSample
        lastPlayCallbackSample = playNow

        // Healthy: engine up AND its render block is being called.
        if engineRunning && rendersAdvancing {
            wedgeSuspectSince = nil
            return
        }

        // Suspicious: VLC thinks it's playing but the pipeline is frozen.
        let since = wedgeSuspectSince ?? Date()
        wedgeSuspectSince = since
        let stuckFor = Date().timeIntervalSince(since)
        guard stuckFor >= 6 else { return }

        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
            .map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        log.log("WEDGE SUSPECTED for \"\(channel.name)\" — stuck \(Int(stuckFor))s | engineRunning=\(engineRunning) startFailStreak=\(AudioOutput.shared.startFailureStreak) rendersAdvancing=\(rendersAdvancing) vlcProducing=\(producing) | vlcState=\(vlcStateName(mediaPlayer.state)) isPlaying=\(mediaPlayer.isPlaying) | bufferedFrames=\(VLCAudioCallbackBridge.bufferedFrames) renderUnderruns=\(VLCAudioCallbackBridge.renderUnderrunCount) droppedFrames=\(VLCAudioCallbackBridge.droppedFrameCount) | route=[\(outputs)]", category: .audioSession)
        // Re-arm so a persistent wedge keeps logging roughly every 6s rather
        // than once, giving the field log a duration signal.
        wedgeSuspectSince = Date()
    }

    // MARK: - Audio Session

    internal func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
            try session.setActive(true)
            log.log("Audio session configured: category=playback, policy=longFormAudio", category: .audioSession)
        } catch {
            log.log("Audio session config FAILED: \(error.localizedDescription)", category: .audioSession)
            self.error = "Failed to configure audio session: \(error.localizedDescription)"
        }
        // Note: the AVAudioEngine (AudioOutput.shared) is started
        // lazily inside startStream(), not here.  Starting it during
        // AudioPlayerService.init causes the unit-test process to
        // deadlock on teardown because the test environment has no
        // valid audio session for the engine to associate with.

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance()
        )

        #if os(iOS)
        // beads_mobilemusic-via1: suspended through a call, the app may first hear of its end here.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if self?.callWatch != nil { self?.checkCallOver() } }
        }
        #endif

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSilenceSecondaryAudio),
            name: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: AVAudioSession.sharedInstance()
        )
    }

    @objc nonisolated private func handleSilenceSecondaryAudio(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt,
              let type = AVAudioSession.SilenceSecondaryAudioHintType(rawValue: typeValue) else { return }
        let hintName: String
        switch type {
        case .begin: hintName = "BEGIN (system audio started, e.g. Siri/Voice Control)"
        case .end: hintName = "END (system audio stopped)"
        @unknown default: hintName = "rawValue(\(typeValue))"
        }
        DebugLogger.shared.log("Secondary audio hint: \(hintName), otherAudioPlaying=\(AVAudioSession.sharedInstance().isOtherAudioPlaying)", category: .interruption)

        // Safety fallback: if .ended interruption never fires (common with
        // CarPlay Siri), the .end hint tells us the other audio stopped.
        // Treat it as the interruption ending and resume.
        // d6q.8: dispatch on interruptedSource (not just interruptedChannel)
        // so library playback also resumes via this path.
        // lir: no shouldResume on this hint, so the PO's shouldResume rule
        // (long path below) deliberately doesn't apply here.
        if type == .end {
            Task { @MainActor in
                // lir: same stale-capture rule as the long .ended path.
                if self.interruptionCaptureIsStale {
                    self.log.log("Secondary audio hint .end: captured source is stale (another source is loaded), dropping it", category: .interruption)
                    self.dropStaleInterruptionCapture()
                }
                guard let capturedSource = self.interruptedSource else { return }
                let sourceDesc: String = {
                    switch capturedSource {
                    case .radio(let ch): return "radio(\"\(ch.name)\")"
                    case .library(_, let idx): return "library(index=\(idx))"
                    case .audiobook(let book): return "audiobook(\"\(book.title)\")"
                    }
                }()
                self.log.log("Secondary audio hint .end: resuming \(sourceDesc)", category: .interruption)
                let (savedAPI, savedElapsed, savedContext) = self.takeInterruptedLibraryState()

                switch capturedSource {
                case .radio(let channel):
                    // beads_mobilemusic-crr: a stop() in the 0.5s gap (e.g.
                    // CarPlay disconnect) must cancel this restart.
                    let generation = self.playbackGeneration
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        guard self.playbackGeneration == generation else {
                            self.log.log("Post-interruption resume cancelled — playback stopped since scheduling", category: .interruption)
                            return
                        }
                        self.resumeAfterInterruption(channel)
                    }
                case .library(let queue, let index):
                    // beads_mobilemusic-crr: a stop() in the 0.5s gap (e.g.
                    // CarPlay disconnect) must cancel this restart.
                    let generation = self.playbackGeneration
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        guard self.playbackGeneration == generation else {
                            self.log.log("Post-interruption resume cancelled — playback stopped since scheduling", category: .interruption)
                            return
                        }
                        guard let api = savedAPI, index < queue.count else {
                            self.log.log("Secondary hint library resume: missing API or index OOB — safe no-op", category: .interruption)
                            return
                        }
                        self.reactivateAndPlayLibraryTrack(queue[index], inQueue: queue, at: index, via: api, seekTo: savedElapsed, queueContext: savedContext)
                    }
                case .audiobook:
                    // uxa.1: unreachable — captureInterruptionSnapshot() never
                    // captures an audiobook source, so interruptedSource is
                    // never .audiobook here. Exhaustive switch requires the case.
                    break
                }
            }
        }
    }

    @objc nonisolated private func handleRouteChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        let inputs = session.currentRoute.inputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        let reasonName: String
        switch reason {
        case .newDeviceAvailable: reasonName = "newDeviceAvailable"
        case .oldDeviceUnavailable: reasonName = "oldDeviceUnavailable"
        case .categoryChange: reasonName = "categoryChange"
        case .override: reasonName = "override"
        case .wakeFromSleep: reasonName = "wakeFromSleep"
        case .noSuitableRouteForCategory: reasonName = "noSuitableRouteForCategory"
        case .routeConfigurationChange: reasonName = "routeConfigurationChange"
        case .unknown: reasonName = "unknown"
        @unknown default: reasonName = "rawValue(\(reasonValue))"
        }

        let isCarPlayOutput = session.currentRoute.outputs.contains { $0.portType == .carAudio }
        let prevRouteDesc: String
        if let prev = userInfo[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription {
            prevRouteDesc = prev.outputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        } else {
            prevRouteDesc = "unknown"
        }

        DebugLogger.shared.log("Route change: reason=\(reasonName), carplay=\(isCarPlayOutput), outputs=[\(outputs)], inputs=[\(inputs)], prev=[\(prevRouteDesc)], otherAudio=\(session.isOtherAudioPlaying)", category: .audioSession)

        // The pause below is a main-actor hop away, and what opens meanwhile would be heard on the
        // speaker: the output is silent until it has run (beads_mobilemusic-v6u1). Nothing is lost.
        let unplugged = reason == .oldDeviceUnavailable
        if unplugged { VLCAudioCallbackBridge.holdForRouteChange() }

        // Route changes can wake the app from suspension — check for any
        // buffering timeouts that expired while the process was suspended.
        Task { @MainActor in
            defer { if unplugged { VLCAudioCallbackBridge.releaseRouteChangeHold() } }
            // The car or the headphones are gone: nothing goes on by itself on the speaker.
            // What plays or is being opened pauses, as on Android, when it would be on the speaker now:
            // not on a Bluetooth handoff or a call's profile swap (beads_mobilemusic-oe4u). What a call
            // interrupted pauses too, so its end resumes nothing, as on Android.
            if reason == .oldDeviceUnavailable {
                self.movingOnSince = nil
                if self.isOnSpeaker, self.interruptedSource != nil || self.isActiveSession || self.isBuffering
                    || self.audiobookSession?.isLoading == true || self.startsAfterCall { self.pause() }
            }
            self.syncState()
        }
    }

    @objc nonisolated private func handleAudioInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        Task { @MainActor in
            switch type {
            case .began:
                self.interruptionBeganCount += 1
                self.log.log("Interruption BEGAN: isActive=\(self.isActiveSession), channel=\"\(self.currentChannel?.name ?? "nil")\", vlcState=\(self.mediaPlayer.state.rawValue), beganCount=\(self.interruptionBeganCount), endedCount=\(self.interruptionEndedCount)", category: .interruption)
                self.logAudioSessionSnapshot("interruption.began")
                // 46u: suppress AVAudioEngine restart during ride-out so a
                // route/format change fired by Siri does not leak audio.
                AudioOutput.shared.noteInterruptionBegan()
                // viaz: a call isn't the listener's pause, so their choice still opens, as on Android. In a
                // call it then waits and starts after it, not what the call interrupted (markChoice).
                let opening = self.openingGeneration == self.playbackGeneration ? self.openingChoice : nil
                defer { if let opening, self.openingGeneration != self.playbackGeneration { opening.open() } }

                // Paused radio that is still recording: the engine that kept
                // the app running in the background has just been stopped.
                if self.radioHold != nil, self.liveStream != nil { self.beginHoldBackgroundTask() }

                // Radio we record: stop from the first moment, so nothing that
                // airs meanwhile is lost (time-shift spec §8). Also a station
                // that waits to connect, or it would start during the call;
                // it plays live afterwards. A .began while
                // already interrupted (a Siri-initiated call posts several)
                // keeps the same recording.
                if let channel = self.currentChannel, self.audiobookSession == nil,
                   (self.isActiveSession && self.liveStream != nil) || self.radioHold?.kind == .interrupted
                    || (!self.isActiveSession && self.isBuffering) {
                    // Cancels a resume an earlier .ended scheduled.
                    self.playbackGeneration += 1
                    self.interruptedSource = .radio(channel)
                    self.interruptedChannel = channel
                    self.interruptionTime = Date()
                    self.holdRadio(.interrupted, buffering: true)
                    return
                }

                // A book or episode pauses, which saves its place: it would go on silently, and
                // could be heard to its end (beads_mobilemusic-ri7v). `.ended` goes on with it.
                if let session = self.audiobookSession {
                    if self.isActiveSession || session.isLoading {
                        let source = self.playbackSource
                        self.pause(bufferingRadio: false)
                        self.heldChoice = nil  // not the listener's pause: as on Android, it holds nothing
                        self.interruptedSource = source
                        return
                    }
                    if case .audiobook = self.interruptedSource { return }  // the same call's next .began
                }

                // Library, and radio libVLC opened itself: keep VLC alive during short interruptions — its internal
                // network-caching buffer (typically 8s) bridges the gap
                // without needing a cold restart.  Only fall back to
                // stopping if the interruption exceeds bufferDuration.
                //
                // d6q.8: capture the full PlaybackSource at .began so the
                // .ended handler can restore it.
                if self.isActiveSession,
                   let snapshot = self.captureInterruptionSnapshot() {
                    // d6q.8: snapshot full source + position BEFORE any teardown.
                    self.interruptedSource = snapshot.source
                    self.interruptedQueueAPI = snapshot.queueAPI
                    self.interruptedElapsedSeconds = snapshot.elapsedSeconds
                    self.interruptedQueueContext = snapshot.queueContext

                    let radioChannel: Channel? = {
                        if case .radio(let channel) = snapshot.source { return channel }
                        return nil
                    }()
                    self.interruptedChannel = radioChannel
                    self.isRidingOutInterruption = true

                    self.log.log("Riding out interruption for \(radioChannel.map { "radio \"\($0.name)\"" } ?? "library source") (VLC cache \(Int(self.bufferDuration))s)", category: .interruption)

                    // Safety net: if the interruption runs longer than VLC's
                    // cache, stop the player until .ended.
                    let interruptionStarted = Date()
                    let capturedSource = snapshot.source   // captured for fallback closure
                    let capturedElapsed = snapshot.elapsedSeconds
                    let fallback = DispatchWorkItem { [weak self] in
                        guard let self, self.isRidingOutInterruption else { return }
                        // Verify we are still in the same interruption context.
                        let sourceStillMatches: Bool = {
                            switch (capturedSource, self.interruptedSource) {
                            case (.radio(let a), .radio(let b)): return a.id == b.id
                            case (.library(_, let ai), .library(_, let bi)): return ai == bi
                            default: return false
                            }
                        }()
                        guard sourceStillMatches else { return }

                        let elapsed = Date().timeIntervalSince(interruptionStarted)
                        self.log.log("Interruption exceeded VLC cache (\(Int(self.bufferDuration))s) — elapsed \(Int(elapsed))s, stopping until it ends", category: .interruption)
                        self.isRidingOutInterruption = false

                        if radioChannel != nil {
                            // Stays loaded as Paused; the next play is live.
                            self.interruptionTime = interruptionStarted
                            self.holdRadio(.interrupted, buffering: false)
                            return
                        }

                        // Another app may have the sound for good, and then no .ended comes:
                        // paused in place. A call's .ended with shouldResume goes on with it.
                        self.pauseSongInPlace(capturedSource, at: capturedElapsed)
                        self.interruptedSource = capturedSource
                        self.log.log("Library interruption exceeded VLC cache — paused in place, waiting for .ended", category: .interruption)
                    }
                    self.interruptionFallbackWorkItem = fallback
                    DispatchQueue.main.asyncAfter(deadline: .now() + self.bufferDuration, execute: fallback)
                } else {
                    // lir: nothing capturable now, so any leftover capture is from
                    // an older interruption whose .ended was missed — drop it, or
                    // this interruption's .ended would resume/tear down that.
                    self.dropStaleInterruptionCapture()
                }

            case .ended:
                self.interruptionEndedCount += 1
                // 46u: clear interruption gate so the engine can restart.
                AudioOutput.shared.noteInterruptionEnded()
                // via1: it may come late, so the call counts as last seen when the app last saw it (PO).
                if self.callWatch != nil { self.checkCallOver() }
                let options = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let shouldResume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                // beganCount > endedCount means a prior .began has not yet been
                // matched by its .ended — another interruption (e.g. an active
                // phone call) may still own audio even though THIS .ended fired.
                let unmatchedBegans = self.interruptionBeganCount - self.interruptionEndedCount
                // d6q.8: log both the legacy channel and the full source for diagnosis.
                let sourceDesc: String = {
                    switch self.interruptedSource {
                    case .radio(let ch): return "radio(\"\(ch.name)\")"
                    case .library(_, let idx): return "library(index=\(idx))"
                    case .audiobook(let book): return "audiobook(\"\(book.title)\")"
                    case nil: return "nil"
                    }
                }()
                self.log.log("Interruption ENDED: interruptedSource=\(sourceDesc), interruptedChannel=\"\(self.interruptedChannel?.name ?? "nil")\", shouldResume=\(shouldResume), ridingOut=\(self.isRidingOutInterruption), beganCount=\(self.interruptionBeganCount), endedCount=\(self.interruptionEndedCount), unmatchedBegans=\(unmatchedBegans)", category: .interruption)
                self.logAudioSessionSnapshot("interruption.ended")

                // Cancel the fallback timer — interruption ended in time
                self.interruptionFallbackWorkItem?.cancel()
                self.interruptionFallbackWorkItem = nil

                // ri7v: the book paused at `.began`, or the song paused after the ride-out (emso), goes on
                // only when iOS says so, and only if it is still the one loaded. A pause or a choice meanwhile cleared it.
                let pausedInPlace: PlaybackSource? = {
                    switch self.interruptedSource {
                    case .audiobook: return self.interruptedSource
                    case .library: return self.isRidingOutInterruption ? nil : self.interruptedSource
                    case .radio, nil: return nil
                    }
                }()
                if let paused = pausedInPlace {
                    self.clearInterruptionState()
                    self.isRidingOutInterruption = false
                    guard shouldResume, let loaded = self.playbackSource, SleepTimer.itemKey(loaded) == SleepTimer.itemKey(paused) else {
                        self.log.log("Interruption ended — \(SleepTimer.itemKey(paused)) not resumed (shouldResume=\(shouldResume))", category: .interruption)
                        return
                    }
                    // The delay and the generation: see the library branch below.
                    let generation = self.playbackGeneration
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        guard self.playbackGeneration == generation, !self.isActiveSession else { return }
                        // Siri ended, but the call it started has the session: the call's end goes on.
                        if self.callHolds {
                            self.log.log("Interruption ended — session still refused, \(SleepTimer.itemKey(paused)) waits", category: .interruption)
                            self.interruptedSource = paused
                            return
                        }
                        self.resume()
                    }
                    return
                }

                // d6q.8: gate on interruptedSource (not just interruptedChannel).
                // Safe no-op guard: if nothing was captured at .began, do nothing —
                // UNLESS an audiobook session is active. A book that played at .began
                // was paused and captured (ri7v, above); one that was paused already,
                // or whose .began was missed, lands here. Without a restart path, a route/format
                // change fired during the interruption (Siri swapping the route)
                // can leave AVAudioEngine stopped with nothing draining VLC's ring
                // buffer — silent playback until the user manually toggles
                // play/pause. Run the same resilient restart the radio/library
                // short-interruption path gets below, but do NOT resume playback:
                // the audiobook's own pause/resume path owns that decision.
                // lir: on the long path the fallback's stop() cleared playbackSource;
                // anything loaded now isn't the interrupted source — never resume
                // over it or tear it down.
                if self.interruptionCaptureIsStale {
                    self.log.log("Interruption ended — captured source is stale (another source is loaded), dropping it", category: .interruption)
                    self.dropStaleInterruptionCapture()
                }
                guard let capturedSource = self.interruptedSource else {
                    if AudioPlayerService.shouldRestartEngineForBareInterruptionEnded(
                        audiobookSessionActive: self.audiobookSession != nil
                    ) {
                        self.log.log("Interruption ended — no captured source but an audiobook session is active: resilient engine restart (no auto-resume)", category: .interruption)
                        // noteInterruptionEnded() already cleared AudioOutput's
                        // isInterrupted gate above — safe to restart now.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            let session = AVAudioSession.sharedInstance()
                            do {
                                try session.setActive(false, options: .notifyOthersOnDeactivation)
                                self.log.log("Audiobook interruption ended: session deactivated to clear stale route", category: .audioSession)
                            } catch {
                                self.log.log("Audiobook interruption ended: session deactivate FAILED: \(error.localizedDescription)", category: .audioSession)
                            }
                            self.assertSessionOwnership(context: "audiobook interruption ended")
                        }
                    } else {
                        self.log.log("Interruption ended but no captured source — safe no-op", category: .interruption)
                    }
                    self.isRidingOutInterruption = false
                    return
                }

                if self.isRidingOutInterruption {
                    // Short interruption — VLC stayed alive with its internal cache.
                    // Just reactivate the audio session so VLC can output again.
                    self.isRidingOutInterruption = false
                    // lir: capture BEFORE clearing (the library branch needs them).
                    let (capturedAPI, savedElapsed, savedContext) = self.takeInterruptedLibraryState()

                    switch capturedSource {
                    case .radio(let channel):
                        self.log.log("Short interruption ended — reactivating audio session for radio \"\(channel.name)\"", category: .interruption)
                        // The delay, the generation and the session cycle: see
                        // the library branch below.
                        let generation = self.playbackGeneration
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            guard self.playbackGeneration == generation else {
                                self.log.log("Post-interruption resume cancelled — playback stopped since scheduling", category: .interruption)
                                return
                            }
                            let vlcAlive = self.isActiveSession && (self.mediaPlayer.isPlaying || self.mediaPlayer.state == .buffering || self.mediaPlayer.state == .opening)
                            self.log.log("VLC post-interruption: alive=\(vlcAlive), state=\(self.vlcStateName(self.mediaPlayer.state)), isPlaying=\(self.mediaPlayer.isPlaying)", category: .interruption)
                            if AudioPlayerService.shouldColdRestartAfterInterruption(vlcAlive: vlcAlive, shouldResume: shouldResume) {
                                // Reactivates the session itself, unless another app has it.
                                self.resumeAfterInterruption(channel)
                                return
                            }
                            do {
                                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                                self.log.log("Short interruption: session deactivated to clear stale route", category: .audioSession)
                            } catch {
                                self.log.log("Short interruption: session deactivate FAILED: \(error.localizedDescription)", category: .audioSession)
                            }
                            // Also restarts AVAudioEngine, which iOS will have stopped.
                            self.assertSessionOwnership(context: "short interruption")
                            // Diagnostic: an active phone call reclaims audio in
                            // the next few seconds (beads_mobilemusic-lfn).
                            self.probePostResumeAudio(context: "short-interruption", channel: channel)
                        }

                    case .library(let queue, let index):
                        // emso: iOS doesn't say to go on, so another app has the sound: paused in place, as a book is.
                        guard shouldResume else {
                            self.log.log("Short interruption ended without shouldResume — library track paused in place", category: .interruption)
                            self.pauseSongInPlace(capturedSource, at: savedElapsed)
                            return
                        }
                        self.log.log("Short interruption ended — reactivating audio session for library track index=\(index)", category: .interruption)
                        // Reactivate the session after a delay that lets the audio route
                        // settle (CarPlay needs time to switch back to media output),
                        // then check if VLC survived.  If not, cold-restart the track.
                        let savedAPI = capturedAPI ?? self.queueAPI
                        // beads_mobilemusic-crr: capture the generation so a stop()
                        // in the 0.5s gap (e.g. CarPlay disconnect right after .ended)
                        // cancels this resume instead of being misread as "VLC died".
                        let generation = self.playbackGeneration
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            guard self.playbackGeneration == generation else {
                                self.log.log("Post-interruption resume cancelled — playback stopped since scheduling", category: .interruption)
                                return
                            }
                            let session = AVAudioSession.sharedInstance()
                            do {
                                try session.setActive(false, options: .notifyOthersOnDeactivation)
                                self.log.log("Short interruption (library): session deactivated to clear stale route", category: .audioSession)
                            } catch {
                                self.log.log("Short interruption (library): session deactivate FAILED: \(error.localizedDescription)", category: .audioSession)
                            }
                            self.assertSessionOwnership(context: "short interruption library")

                            let vlcAlive = self.isActiveSession && (self.mediaPlayer.isPlaying || self.mediaPlayer.state == .buffering || self.mediaPlayer.state == .opening)
                            self.log.log("VLC post-interruption (library): alive=\(vlcAlive), state=\(self.vlcStateName(self.mediaPlayer.state)), isPlaying=\(self.mediaPlayer.isPlaying)", category: .interruption)

                            if vlcAlive {
                                self.log.log("VLC survived library interruption — seamless resume at index=\(index)", category: .interruption)
                            } else {
                                self.log.log("VLC died during library interruption — cold restarting track at index=\(index)", category: .interruption)
                                guard let api = savedAPI, index < queue.count else {
                                    self.log.log("Library interruption resume: missing API or index out of bounds — safe no-op", category: .interruption)
                                    return
                                }
                                self.restartLibraryTrack(queue[index], inQueue: queue, at: index, via: api, seekTo: savedElapsed, queueContext: savedContext)
                            }
                        }

                    case .audiobook:
                        // uxa.1: unreachable — captureInterruptionSnapshot() never
                        // captures an audiobook source, so isRidingOutInterruption
                        // is never set true for one. Exhaustive switch requires
                        // the case; audiobooks resume via resume()/pauseAudiobook().
                        break
                    }

                } else {
                    // Radio we record, or a long interruption: VLC is already
                    // paused or stopped.  Dispatch on source type.
                    // beads_mobilemusic-lir: capture BEFORE clearing, or the
                    // library restart below always sees nil and no-ops.
                    let (savedAPI, savedElapsed, savedContext) = self.takeInterruptedLibraryState()

                    // beads_mobilemusic-lir (PO): honor iOS's shouldResume for
                    // radio AND library. Not resuming = finish the teardown the
                    // fallback's interruption-mode stop() deferred.
                    guard let plan = AudioPlayerService.longInterruptionResumePlan(
                        source: capturedSource, api: savedAPI, elapsed: savedElapsed, shouldResume: shouldResume
                    ) else {
                        self.log.log("Interruption ended — not resuming (shouldResume=\(shouldResume))", category: .interruption)
                        self.interruptionTime = nil
                        if self.radioHold != nil {
                            // Keep the buffer for the user's Play (spec E11).
                            self.holdRadio(.paused, buffering: true)
                        } else {
                            self.finishGenuineStopTeardown()
                        }
                        return
                    }

                    switch plan {
                    case .radio(let channel):
                        self.log.log("Scheduling 500ms delayed restart for radio \"\(channel.name)\"", category: .interruption)
                        // beads_mobilemusic-crr: a stop() in the 0.5s gap (e.g.
                        // CarPlay disconnect) must cancel this restart.
                        let generation = self.playbackGeneration
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            guard self.playbackGeneration == generation else {
                                self.log.log("Post-interruption resume cancelled — playback stopped since scheduling", category: .interruption)
                                return
                            }
                            self.resumeAfterInterruption(channel)
                        }

                    case .library(let queue, let index, let api, let elapsed):
                        // d6q.8: library long interruption — VLC was stopped by
                        // the fallback; no time-shift buffer is involved.
                        // Restart the track at the captured index and seek to
                        // the saved position.
                        self.log.log("Scheduling 500ms delayed restart for library track index=\(index)", category: .interruption)
                        self.interruptedSource = capturedSource  // still waiting; the restart clears it
                        // beads_mobilemusic-crr: a stop() in the 0.5s gap (e.g.
                        // CarPlay disconnect) must cancel this restart.
                        let generation = self.playbackGeneration
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            guard self.playbackGeneration == generation else {
                                self.log.log("Post-interruption resume cancelled — playback stopped since scheduling", category: .interruption)
                                // Something else was chosen. A newer interruption has saved its API.
                                if case .library = self.interruptedSource, self.interruptedQueueAPI == nil { self.dropStaleInterruptionCapture() }
                                return
                            }
                            self.reactivateAndPlayLibraryTrack(queue[index], inQueue: queue, at: index, via: api, seekTo: elapsed, queueContext: savedContext)
                        }
                    }
                }

            @unknown default:
                self.log.log("Interruption UNKNOWN type: \(typeValue)", category: .interruption)
                break
            }
        }
    }

    /// beads_mobilemusic-emso (parity-t68.59), as on Android: a song another app took the sound from pauses as the
    /// listener's own pause. It stays loaded at the place it was taken, the timer keeps its time, and only the
    /// listener's Play goes on, the car's neither (something is loaded).
    private func pauseSongInPlace(_ source: PlaybackSource, at elapsed: Double?) {
        if let elapsed {  // the player went on after the place that was heard; the hold is what's shown and resumed
            sleepHold = SleepHold(itemKey: SleepTimer.itemKey(source), position: elapsed, atEnd: false)
            trackElapsed = elapsed
        }
        pause()
    }

    /// Returns the captured library API/elapsed/queue context, then clears
    /// ALL interruption state (nothing left for a later .ended to resume).
    internal func takeInterruptedLibraryState() -> (api: NavidromeAPI?, elapsed: Double?, context: InterruptionSnapshot.LibraryQueueContext?) {
        defer { clearInterruptionState() }
        return (interruptedQueueAPI, interruptedElapsedSeconds, interruptedQueueContext)
    }

    /// lir: long-path capture (fallback stop() cleared playbackSource) while
    /// something else has since loaded — resuming it would hijack that source.
    /// Interrupted radio stays loaded, so there the loaded source is the capture.
    internal var interruptionCaptureIsStale: Bool {
        !isRidingOutInterruption && radioHold?.kind != .interrupted && playbackSource != nil && interruptedSource != nil
    }

    /// lir: drops a capture that will never be resumed AND undoes what the
    /// fallback stop() kept alive for it. A radio capture kept time-shift
    /// recording, interruptionTime and SXM polling; the engine was left flagged
    /// to run (bd tpu). The engine is only torn down when nothing is loaded, so
    /// a loaded audiobook keeps playing.
    internal func dropStaleInterruptionCapture() {
        guard interruptedSource != nil || interruptedChannel != nil else { return }
        let wasRadio = interruptedChannel != nil
        clearInterruptionState()
        if wasRadio {
            discardTimeShift()
            interruptionTime = nil
            sxmService.stopPolling()
        }
        if playbackSource == nil { finishGenuineStopTeardown() }
    }

    /// Drops every captured interrupted* field — cancels any pending resume.
    internal func clearInterruptionState() {
        interruptedChannel = nil
        interruptedSource = nil
        interruptedQueueAPI = nil
        interruptedElapsedSeconds = nil
        interruptedQueueContext = nil
    }

    private func logAudioSessionSnapshot(_ context: String) {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        let inputs = session.currentRoute.inputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        let isCarPlay = session.currentRoute.outputs.contains { $0.portType == .carAudio }
        log.log("Session[\(context)]: cat=\(session.category.rawValue), mode=\(session.mode.rawValue), otherAudio=\(session.isOtherAudioPlaying), silenceHint=\(session.secondaryAudioShouldBeSilencedHint), carplay=\(isCarPlay), outputs=[\(outputs)], inputs=[\(inputs)]", category: .audioSession)
    }

    /// Diagnostic probe: after we resume from an interruption, sample the audio
    /// session a few times over the next several seconds.  The original
    /// CarPlay-during-call report (beads_mobilemusic-lfn) could not be confirmed
    /// because nothing logged whether another audio source (a phone call) was
    /// still active *after* we reactivated.  If a call reclaims audio here, the
    /// route/otherAudio/silenceHint will shift in these samples.
    ///
    /// Instrumentation only — does NOT change resume behavior.
    private func probePostResumeAudio(context: String, channel: Channel) {
        // Sample at +1s, +3s, +6s after resume.
        for delay in [1.0, 3.0, 6.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                let session = AVAudioSession.sharedInstance()
                let outputs = session.currentRoute.outputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
                self.log.log("PostResumeProbe[\(context)] +\(Int(delay))s: otherAudio=\(session.isOtherAudioPlaying), silenceHint=\(session.secondaryAudioShouldBeSilencedHint), vlcState=\(self.vlcStateName(self.mediaPlayer.state)), vlcPlaying=\(self.mediaPlayer.isPlaying), outputs=[\(outputs)], channel=\"\(channel.name)\"", category: .interruption)
            }
        }
    }

    /// Automatic resume of radio: from its buffer if it has one, else live.
    /// Waits while another app or a call owns the session (beads_mobilemusic-lfn).
    internal func resumeAfterInterruption(_ channel: Channel) {
        if isOtherAudioPlaying {
            log.log("Radio resume deferred — other audio owns the session", category: .interruption)
            scheduleDeferredReconnect(for: channel)
        } else {
            reactivateAndPlay(channel: channel)
        }
    }

    internal var isSessionRefused: Bool {
        if let sessionAvailableOverride { return !sessionAvailableOverride }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            return false
        } catch {
            log.log("Activating the audio session for Play failed: \(error.localizedDescription)", category: .audioSession)
            return Self.refusesPlay(error)
        }
    }

    // MARK: - A choice during a call (beads_mobilemusic-via1)

    nonisolated static let startsAfterCallText = "Starts after your call"

    /// Ringing, a phone call or a VoIP one, as CallKit lists them. The app's one call check (CarPlay too).
    internal var isInCall: Bool {
        if let callActiveOverride { return callActiveOverride }
        #if os(iOS)
        return callObserver.calls.contains { !$0.hasEnded }
        #else
        return false
        #endif
    }

    /// Whether a call holds back what would start now: nothing plays over a call, nor unheard. CallKit is
    /// asked first: asking for the session during a VoIP call that leaves it to us would take it from the call.
    internal var callHolds: Bool { !playsThroughCall && (isInCall || isSessionRefused) }

    /// The listener chose what is being loaded: in a call it starts once the call is over, instead of what
    /// the call interrupted. Only the last choice does.
    internal func markChoice() {
        heldChoice = nil
        startsAfterCall = callHolds
        guard startsAfterCall else { return }
        callLastSeenAt = callClock()
        clearInterruptionState()
        isRidingOutInterruption = false
        interruptionFallbackWorkItem?.cancel()
        interruptionFallbackWorkItem = nil
        watchCall()
    }

    /// Whether a call holds back this start: it stays loaded and paused, see `markChoice`.
    internal func heldByCall() -> Bool {
        guard callHolds else {
            startsAfterCall = false
            // Another choice starts: the interrupted station's saved audio goes.
            setAside?.stream.close()
            setAside = nil
            return false
        }
        log.log("In a call: held back\(startsAfterCall ? ", starts after it" : "")", category: .interruption)
        isActiveSession = false
        isBuffering = false
        isPlaying = false
        return true
    }

    /// In a call, the interrupted station's saved audio isn't given up for a choice that can't start yet.
    internal func setAsideSavedAudio() {
        guard startsAfterCall, setAside == nil, let channel = currentChannel, let hold = radioHold, let stream = liveStream else { return }
        setAside = (channel, hold, stream, liveStreamID)
        liveStream = nil  // its capture goes on; its events wait, see handleCapture
        VLCAudioCallbackBridge.detachPlayer()  // before the hold ends: none of its queued audio may come out
        radioHold = nil
        holdTimer?.invalidate()
        holdTimer = nil
        refreshTimeShiftStatus()  // its status is hidden meanwhile
    }

    internal func watchCall() {
        guard callWatch == nil else { return }
        // ponytail: polls. CXCallObserverDelegate tells the call's end, but not when iOS gives the session back.
        callWatch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkCallOver() }
        }
    }

    internal func checkCallOver() {
        if isInCall { return callLastSeenAt = callClock() }
        if startsAfterCall, isSessionRefused { return callLastSeenAt = callClock() }  // a call CallKit doesn't list
        // PO: noticed long after the call (the app was suspended), it doesn't start hours later.
        let late = callLastSeenAt.map { callClock().timeIntervalSince($0) > 5 * 60 } ?? false
        let starts = startsAfterCall && !late
        restoreSetAside()
        endCallWait()
        if late { refreshNowPlayingInfo() }  // the label goes
        guard starts else { return }
        log.log("Call over: starting what was chosen during it", category: .interruption)
        resume()
    }

    /// The interrupted station is loaded again: it goes on from its saved audio. Else that goes.
    internal func restoreSetAside() {
        guard let aside = setAside else { return }
        setAside = nil
        guard case .radio(let loaded) = playbackSource, loaded.id == aside.channel.id, liveStream == nil else {
            return aside.stream.close()
        }
        retirePlayer()  // its player was stopped meanwhile, perhaps not yet done: Play reopens the saved audio
        liveStream = aside.stream
        liveStreamID = aside.id
        radioHold = aside.hold
        holdRadio(.paused, buffering: true)
    }

    /// Nothing waits for the call's end any more.
    internal func endCallWait() {
        startsAfterCall = false
        playsThroughCall = false
        setAside?.stream.close()
        setAside = nil
        callWatch?.invalidate()
        callWatch = nil
    }

    /// Any other error isn't a call, and may never go away by itself.
    nonisolated static func refusesPlay(_ error: Error) -> Bool {
        let code = AVAudioSession.ErrorCode(rawValue: (error as NSError).code)
        return code == .insufficientPriority || code == .siriIsRecording
    }

    private func reactivateAndPlay(channel: Channel) {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        log.log("reactivateAndPlay: channel=\"\(channel.name)\", buffer=\(liveStream != nil), outputs=[\(outputs)]", category: .audioSession)

        // Unconditionally cycle deactivate→activate to release the stale
        // audio route (CarPlay/Siri/phone-call interruptions leave VLC
        // unable to reconnect otherwise) AND restart the AVAudioEngine
        // that the deactivation will have stopped.  Routing through the
        // helper keeps the engine-restart logic in one place.
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            log.log("reactivateAndPlay: session deactivated to clear stale route", category: .audioSession)
        } catch {
            log.log("reactivateAndPlay: session deactivate FAILED: \(error.localizedDescription)", category: .audioSession)
        }
        assertSessionOwnership(context: "reactivateAndPlay")

        if !resumeFromBuffer() {
            play(channel: channel, userInitiated: false)
        }
        // Diagnostic: if a phone call is still active, it should reclaim audio
        // in the next few seconds (beads_mobilemusic-lfn).
        probePostResumeAudio(context: "radio", channel: channel)
    }

    // MARK: - Interruption capture/restore helpers (d6q.8)

    /// Snapshot of the player state at interruption .began.
    /// Extracted into a named struct so unit tests can exercise the
    /// capture logic without instantiating a live audio session.
    struct InterruptionSnapshot {
        let source: PlaybackSource
        /// NavidromeAPI retained for library-track URL construction.
        /// Nil for radio sources.
        let queueAPI: NavidromeAPI?
        /// VLC elapsed position at capture (seconds ≥ 0), nil if unknown.
        let elapsedSeconds: Double?
        /// beads_mobilemusic-lir: queue state stop() wipes. Library only.
        var queueContext: LibraryQueueContext? = nil

        struct LibraryQueueContext: Equatable {
            let displayArtistName: String?
            let shuffleOrder: [Int]
            let shufflePosition: Int
        }
    }

    /// Captures the current playback state into an `InterruptionSnapshot`.
    ///
    /// Called at AVAudioSession interruption `.began` to record what should
    /// be restored when the interruption ends.  Returns `nil` if nothing is
    /// playing (safe no-op guard).
    ///
    /// This method is `internal` (not `private`) so unit tests can call it
    /// directly and assert snapshot contents.
    func captureInterruptionSnapshot() -> InterruptionSnapshot? {
        guard let source = playbackSource else { return nil }
        // uxa.1: audiobooks/podcasts have their own pause/resume path
        // (pauseAudiobook()/resume() via audiobookSession) and don't
        // participate in the radio/library ride-out-and-restore machinery
        // below (time-shift capture, queue reactivation) — excluding this
        // case here keeps existing audiobook interruption behavior
        // unchanged while still fixing the PlaybackSource seam it shares
        // with radio/library.
        if case .audiobook = source { return nil }
        // VLC elapsed: intValue is -1 when unknown; clamp to nil.
        let vlcMs = mediaPlayer.time.intValue
        let elapsed: Double? = vlcMs > 0 ? Double(vlcMs) / 1000.0 : nil
        // queueAPI is only meaningful for library sources.
        let api: NavidromeAPI? = {
            if case .library = source { return queueAPI }
            return nil
        }()
        let context: InterruptionSnapshot.LibraryQueueContext? = {
            guard case .library = source else { return nil }
            return .init(displayArtistName: queueDisplayArtistName, shuffleOrder: shuffleOrder, shufflePosition: shufflePosition)
        }()
        return InterruptionSnapshot(source: source, queueAPI: api, elapsedSeconds: elapsed, queueContext: context)
    }

    /// Whether the `.ended` handler's "no captured source" branch should still
    /// run the resilient engine-restart dance for an active audiobook session.
    /// `captureInterruptionSnapshot()` never captures `.audiobook`, so this is
    /// the only signal that an audiobook was interrupted. Extracted as a
    /// static pure predicate (mirrors `AudioOutput.shouldRestartEngineOnConfigChange`)
    /// so the decision is unit-testable without a live AVAudioSession/engine.
    nonisolated static func shouldRestartEngineForBareInterruptionEnded(audiobookSessionActive: Bool) -> Bool {
        audiobookSessionActive
    }

    /// beads_mobilemusic-crr: after a short ride-out interruption ends with VLC
    /// dead, may we cold-restart playback? Only if the system said the app may
    /// resume (`.shouldResume`). Car-off/USB-unplug ends interruptions with
    /// shouldResume=false — restarting then resurrects audio on the phone
    /// speaker. Pure static predicate (mirrors
    /// `shouldRestartEngineForBareInterruptionEnded`) for unit-testability.
    nonisolated static func shouldColdRestartAfterInterruption(vlcAlive: Bool, shouldResume: Bool) -> Bool {
        !vlcAlive && shouldResume
    }

    /// beads_mobilemusic-lir: what a long-interruption `.ended` should resume.
    enum LongInterruptionResumePlan {
        case radio(Channel)
        case library(queue: [Track], index: Int, api: NavidromeAPI, elapsed: Double?)
    }

    /// Pure decision for the long-interruption `.ended` branch. nil = do not
    /// resume: the system withheld `.shouldResume` (PO decision, radio AND
    /// library — same rule as `shouldColdRestartAfterInterruption`), nothing
    /// was captured, a library snapshot lacks its API / index is out of
    /// bounds, or the source is an audiobook (own resume path).
    nonisolated static func longInterruptionResumePlan(
        source: PlaybackSource?,
        api: NavidromeAPI?,
        elapsed: Double?,
        shouldResume: Bool
    ) -> LongInterruptionResumePlan? {
        guard shouldColdRestartAfterInterruption(vlcAlive: false, shouldResume: shouldResume),
              let source else { return nil }
        switch source {
        case .radio(let channel):
            return .radio(channel)
        case .library(let queue, let index):
            guard let api, queue.indices.contains(index) else { return nil }
            return .library(queue: queue, index: index, api: api, elapsed: elapsed)
        case .audiobook:
            return nil
        }
    }

    /// Reactivates the audio session and cold-restarts a library track, then
    /// seeks to `elapsedSeconds` (if available and > 0) after a brief buffer
    /// delay.
    ///
    /// Mirrors `reactivateAndPlay(channel:)` for the library path.
    internal func reactivateAndPlayLibraryTrack(
        _ track: Track,
        inQueue queue: [Track],
        at index: Int,
        via api: NavidromeAPI,
        seekTo elapsedSeconds: Double?,
        queueContext: InterruptionSnapshot.LibraryQueueContext?
    ) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            log.log("reactivateAndPlayLibraryTrack: session deactivated to clear stale route", category: .audioSession)
        } catch {
            log.log("reactivateAndPlayLibraryTrack: session deactivate FAILED: \(error.localizedDescription)", category: .audioSession)
        }
        assertSessionOwnership(context: "reactivateAndPlayLibraryTrack")
        restartLibraryTrack(track, inQueue: queue, at: index, via: api, seekTo: elapsedSeconds, queueContext: queueContext)
    }

    /// Cold-restarts a library track after an interruption (session already
    /// reactivated): restores queue state, starts the track, and does a muted,
    /// stale-guarded seek to `elapsedSeconds`. Shared by the long and short paths.
    internal func restartLibraryTrack(
        _ track: Track,
        inQueue queue: [Track],
        at index: Int,
        via api: NavidromeAPI,
        seekTo elapsedSeconds: Double?,
        queueContext: InterruptionSnapshot.LibraryQueueContext?
    ) {
        // bug 8jq: startLibraryTrack() below plays from position 0 immediately;
        // the seek to the saved position only lands after the heuristic delay
        // below, so real audio flows from the track's start in the meantime.
        // Mute across that window so the listener only hears the seeked-to
        // position, not a blip of the intro.
        let hasSeek = (elapsedSeconds ?? 0) > 0
        if hasSeek {
            AudioOutput.shared.setMuted(true)
        }
        // beads_mobilemusic-lir: the fallback's stop() wiped queueAPI/index/
        // shuffle; without restoring them advance()/next/previous no-op and
        // playback dies at the end of the resumed track.
        applyLibraryQueueState(
            queueCount: queue.count, index: index,
            displayArtistName: queueContext?.displayArtistName, api: api,
            shuffleOrder: queueContext?.shuffleOrder ?? [],
            shufflePosition: queueContext?.shufflePosition ?? 0
        )
        startLibraryTrack(track, inQueue: queue, at: index, via: api)
        // sn6g: until the seek is made the player is near 0, and a pause or the sleep timer
        // would save that. The hold is the place they save (and show) meanwhile.
        if hasSeek, let elapsedSeconds, let source = playbackSource {
            sleepHold = SleepHold(itemKey: SleepTimer.itemKey(source), position: elapsedSeconds, atEnd: false)
            trackElapsed = elapsedSeconds
        }
        // S1: a track that follows by itself keeps playbackGeneration, so also check
        // the resumed track is still current before seeking.
        // ponytail: re-picking the very same track/index within 1s still gets
        // seeked; add a per-start token if that ever matters.
        let generation = playbackGeneration
        // Seek to saved position after VLC has had time to buffer.
        // A 1-second delay is heuristic; VLC needs to parse the media
        // before time-setting is honoured.
        if let elapsed = elapsedSeconds, elapsed > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                guard self.playbackGeneration == generation,
                      case .library(_, let currentIndex) = self.playbackSource,
                      currentIndex == index, self.currentTrack?.id == track.id else {
                    // Something else started/stopped — never leave it muted.
                    AudioOutput.shared.setMuted(false)
                    self.log.log("Library interruption resume: seek skipped — playback changed since restart", category: .interruption)
                    return
                }
                let ms = Int32(exactly: max(0, elapsed * 1000).rounded()) ?? Int32(max(0, elapsed * 1000))
                self.mediaPlayer.time = VLCTime(int: ms)
                self.sleepHold = nil  // the player has the place now
                // Drop any pre-seek samples already sitting in the ring buffer
                // so the render thread doesn't play a stray frame from position 0.
                VLCAudioCallbackBridge.flushBuffer()
                self.log.log("Library interruption resume: seeked to \(String(format: "%.1f", elapsed))s after restart", category: .interruption)
                // Give the buffer a brief moment to refill from the new
                // position before unmuting.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    AudioOutput.shared.setMuted(false)
                }
            }
        }
    }

    /// Deactivate→reactivate the session so iOS formally hands audio focus
    /// to Adagio.  A bare setActive(true) is a no-op when the session is
    /// already active, which leaves remote-command registration with
    /// whichever app held focus previously — steering-wheel next/prev then
    /// routes there instead of us.  Only runs the deactivate step when
    /// another app currently holds focus; otherwise this is a cheap no-op.
    ///
    /// CRITICAL: setActive(false) on a session that AVAudioEngine is bound
    /// to causes the engine to stop, and setActive(true) does NOT
    /// auto-restart it.  This helper restarts AudioOutput at the end so
    /// every caller gets a working engine on return.  Same applies to a
    /// bare setActive(true) — an earlier interruption may have stopped
    /// the engine without our knowledge, so the resilient restart is
    /// always worth running.
    @discardableResult
    internal func assertSessionOwnership(context: String) -> Bool {
        let session = AVAudioSession.sharedInstance()
        let otherPlaying = session.isOtherAudioPlaying
        // 46u: stuck-flag safety — every deliberate-play path that comes
        // through here must be allowed to start the engine regardless of
        // notification balance (unmatched .began with no .ended).
        AudioOutput.shared.clearInterruptionGateForDeliberatePlay()
        do {
            if otherPlaying {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
                log.log("\(context): session deactivated to take over from other app", category: .audioSession)
            }
            try session.setActive(true)
            log.log("\(context): session active (otherWasPlaying=\(otherPlaying))", category: .audioSession)
            AudioOutput.shared.start()
            return otherPlaying
        } catch {
            log.log("\(context): session takeover FAILED: \(error.localizedDescription)", category: .audioSession)
            // Try to bring the engine back regardless — the session may
            // still be usable even if the cycle errored.
            AudioOutput.shared.start()
            return false
        }
    }
}
