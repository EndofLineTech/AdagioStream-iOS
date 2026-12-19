import Foundation

/// Carries out the widget's Play and Pause, also when the system has just
/// started the app for it.
@MainActor
final class WidgetPlayback {
    static let shared = WidgetPlayback()

    enum Action { case nothing, pause, resume, resumeLastPlayed }

    static func action(play: Bool, isLoaded: Bool, isPlaying: Bool, isStarting: Bool, hasError: Bool) -> Action {
        guard play else { return isLoaded && (isPlaying || isStarting) ? .pause : .nothing }
        guard isLoaded else { return .resumeLastPlayed }
        return isPlaying || (isStarting && !hasError) ? .nothing : .resume
    }

    private let audioPlayer = AudioPlayerService.shared
    private let providerManager: ProviderManager
    private let timeLimit: TimeInterval
    private var isLookingUp = false

    /// - Parameter timeLimit: for finding the last item. With the wait for its
    ///   start this stays below the 30 s the system gives an intent.
    init(providerManager: ProviderManager? = nil, timeLimit: TimeInterval = 17) {
        self.providerManager = providerManager ?? .shared
        self.timeLimit = timeLimit
    }

    /// Returns when playback has started or failed, because the system may
    /// suspend the app after that.
    func perform(play: Bool) async {
        let action = Self.action(
            play: play,
            isLoaded: audioPlayer.hasActivePlayback,
            isPlaying: audioPlayer.isPlaying,
            isStarting: audioPlayer.isActiveSession || audioPlayer.isBuffering,
            hasError: audioPlayer.error != nil
        )
        switch action {
        case .nothing:
            break
        case .pause:
            audioPlayer.pause()
        case .resume:
            // The listener's own Play, also after the sleep timer paused.
            audioPlayer.resume()
            await waitForStart()
        case .resumeLastPlayed:
            // Not resume(): with nothing loaded that plays the last station,
            // even when a book or a song was played after it.
            if await resumeLastPlayed() { await waitForStart() }
        }
        // The system reloads the widget once this returns.
        NowPlayingWidgetWriter.shared.update()
    }

    private func waitForStart() async {
        await wait(until: Date().addingTimeInterval(8)) { audioPlayer.isActiveSession || audioPlayer.error != nil }
    }

    /// False when there was nothing to start.
    private func resumeLastPlayed() async -> Bool {
        let lastPlayed = LastPlayedResume(audioPlayer: audioPlayer, providerManager: providerManager)
        guard lastPlayed.isAnythingStored, !isLookingUp else { return false }
        isLookingUp = true
        defer { isLookingUp = false }
        let stillWanted = lastPlayed.stillWanted()
        let deadline = Date().addingTimeInterval(timeLimit)
        let settings = await loadSettings()
        defer { withExtendedLifetime(settings) {} }

        let mayBeLoading = !providerManager.didHydrateProviders || providerManager.isLoading || providerManager.visibleChannels.isEmpty
        await wait(until: deadline) { providerManager.didHydrateProviders }
        var target = lastPlayed.target()
        if target == nil, mayBeLoading, providerManager.didHydrateProviders {
            var isDone = false
            Task { [providerManager] in
                await providerManager.loadChannels()  // joins a running load
                isDone = true
            }
            await wait(until: deadline) {
                target = lastPlayed.target()
                return target != nil || isDone
            }
            target = target ?? lastPlayed.target()
        }
        guard let target, stillWanted() else { return false }

        if case .channel(let channel) = target {
            audioPlayer.channels = providerManager.visibleChannels
            audioPlayer.play(channel: channel)
            return true
        }
        var started: Bool?
        let lookup = Task { started = await lastPlayed.playOnDemand(target, reason: "Widget") }
        await wait(until: deadline) { started != nil }
        // Too slow: drop the request, so nothing starts playing long after the
        // press. A download is still found.
        lookup.cancel()
        await lookup.value
        return started ?? false
    }

    /// The app's windows load the settings, and the player needs them (offline
    /// mode, buffer length). Started for the button there are no windows, so this
    /// loads them; the caller keeps the result until playback has begun.
    private func loadSettings() async -> SettingsViewModel {
        let settings = audioPlayer.settingsViewModel ?? SettingsViewModel(
            audioPlayer: audioPlayer, providerManager: providerManager,
            settingsFilename: Constants.StorageKeys.settings, automaticallyLoad: false
        )
        if !settings.hasLoadedSettings { await settings.loadSettings() }
        return settings
    }

    // ponytail: polls, as it waits for several unrelated values. At most 25 s a press.
    private func wait(until deadline: Date, for done: () -> Bool) async {
        while !done(), Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
    }
}
