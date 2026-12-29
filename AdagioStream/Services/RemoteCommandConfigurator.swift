import MediaPlayer

/// The slice of MPRemoteCommand the configurator touches; tests substitute a
/// recording fake. The handler receives the event's seek position (nil unless
/// it is a change-playback-position event) instead of the event itself,
/// because MPRemoteCommandEvent can't be constructed outside MediaPlayer.
protocol RemoteCommandHandle: AnyObject {
    var isEnabled: Bool { get set }
    func addTarget(action: @escaping (_ positionTime: Double?) -> MPRemoteCommandHandlerStatus) -> Any
    func removeTarget(_ target: Any?)
}

extension MPRemoteCommand: RemoteCommandHandle {
    func addTarget(action: @escaping (_ positionTime: Double?) -> MPRemoteCommandHandlerStatus) -> Any {
        addTarget(handler: { event in action((event as? MPChangePlaybackPositionCommandEvent)?.positionTime) })
    }
}

/// What the remote commands drive. AudioPlayerService conforms.
@MainActor
protocol RemoteCommandTarget: AnyObject {
    var playbackSource: PlaybackSource? { get }
    var currentAudiobook: Audiobook? { get }
    func playPressed()
    func pause()
    func togglePlayPause()
    func stopFromUser()
    func skipToNextChapter()
    func skipToPreviousChapter()
    func playNextInQueue()
    func playPreviousInQueue()
    func playNext()
    func playPrevious()
    func seekFromRemoteCommand(toSeconds positionSeconds: Double)
}

/// beads_mobilemusic-aqz.3: owns the MPRemoteCommandCenter targets — their
/// registration, teardown, and per-source enable/disable state. Handlers
/// capture the target weakly and hop to the main actor before dispatching.
@MainActor
final class RemoteCommandConfigurator {
    struct Commands {
        var play, pause, togglePlayPause, stop: RemoteCommandHandle
        var nextTrack, previousTrack: RemoteCommandHandle
        var skipForward, skipBackward, seekForward, seekBackward: RemoteCommandHandle
        var changePlaybackPosition: RemoteCommandHandle

        static var system: Commands {
            let c = MPRemoteCommandCenter.shared()
            return Commands(
                play: c.playCommand, pause: c.pauseCommand,
                togglePlayPause: c.togglePlayPauseCommand, stop: c.stopCommand,
                nextTrack: c.nextTrackCommand, previousTrack: c.previousTrackCommand,
                skipForward: c.skipForwardCommand, skipBackward: c.skipBackwardCommand,
                seekForward: c.seekForwardCommand, seekBackward: c.seekBackwardCommand,
                changePlaybackPosition: c.changePlaybackPositionCommand
            )
        }
    }

    private let commands: Commands
    private var registrations: [(RemoteCommandHandle, Any)] = []
    private let log = DebugLogger.shared

    init(commands: Commands = .system) {
        self.commands = commands
    }

    /// Registers every handler. Safe to call again: existing targets are
    /// removed first so handlers never double-fire.
    func configure(target: RemoteCommandTarget) {
        teardown()

        register(commands.play) { [weak target] _ in
            DebugLogger.shared.log("Remote command: PLAY", category: .remoteCommand)
            Task { @MainActor in target?.playPressed() }
            return .success
        }

        register(commands.pause) { [weak target] _ in
            DebugLogger.shared.log("Remote command: PAUSE", category: .remoteCommand)
            Task { @MainActor in target?.pause() }
            return .success
        }

        register(commands.togglePlayPause) { [weak target] _ in
            DebugLogger.shared.log("Remote command: TOGGLE_PLAY_PAUSE", category: .remoteCommand)
            Task { @MainActor in target?.togglePlayPause() }
            return .success
        }

        register(commands.stop) { [weak target] _ in
            DebugLogger.shared.log("Remote command: STOP", category: .remoteCommand)
            Task { @MainActor in target?.stopFromUser() }
            return .success
        }

        commands.nextTrack.isEnabled = true
        register(commands.nextTrack) { [weak target] _ in
            DebugLogger.shared.log("Remote command: NEXT_TRACK", category: .remoteCommand)
            Task { @MainActor in
                guard let target else { return }
                // ciu.1: an active audiobook maps next/prev-track to chapter skip
                // (CarPlay now-playing + lock screen both route through here).
                if target.currentAudiobook != nil {
                    target.skipToNextChapter()
                    return
                }
                // d6q.1: route to queue navigation in library mode;
                // retain existing radio channel-cycling otherwise.
                if case .library = target.playbackSource {
                    target.playNextInQueue()
                } else {
                    target.playNext()
                }
            }
            return .success
        }

        commands.previousTrack.isEnabled = true
        register(commands.previousTrack) { [weak target] _ in
            DebugLogger.shared.log("Remote command: PREVIOUS_TRACK", category: .remoteCommand)
            Task { @MainActor in
                guard let target else { return }
                // ciu.1: an active audiobook maps next/prev-track to chapter skip.
                if target.currentAudiobook != nil {
                    target.skipToPreviousChapter()
                    return
                }
                // d6q.1: route to queue navigation in library mode;
                // retain existing radio channel-cycling otherwise.
                if case .library = target.playbackSource {
                    target.playPreviousInQueue()
                } else {
                    target.playPrevious()
                }
            }
            return .success
        }

        commands.skipForward.isEnabled = false
        commands.skipBackward.isEnabled = false
        commands.seekForward.isEnabled = false
        commands.seekBackward.isEnabled = false

        // Scrubber: enabled dynamically per source via update(for:).
        // Disabled here at init; enabled when a library queue or a book starts.
        commands.changePlaybackPosition.isEnabled = false
        register(commands.changePlaybackPosition) { [weak target] positionTime in
            guard target != nil, let positionSeconds = positionTime else {
                return .commandFailed
            }
            DebugLogger.shared.log("Remote command: CHANGE_PLAYBACK_POSITION pos=\(String(format: "%.1f", positionSeconds))s", category: .remoteCommand)
            Task { @MainActor [weak target] in
                guard let target, RemoteCommandConfigurator.isScrubbable(target.playbackSource) else { return }
                target.seekFromRemoteCommand(toSeconds: positionSeconds)
            }
            return .success
        }
    }

    /// Removes every target this configurator registered.
    func teardown() {
        for (command, token) in registrations {
            command.removeTarget(token)
        }
        registrations.removeAll()
    }

    /// Update the enable/disable state of source-dependent remote commands.
    ///
    /// Called whenever `playbackSource` changes (track start, radio start, stop).
    /// Enables the scrubber for library tracks and books/episodes (not radio),
    /// without re-registering handlers (which would double-fire them).
    func update(for source: PlaybackSource?) {
        let scrubbable = Self.isScrubbable(source)

        // next/prev: enabled for both modes (radio: channel cycling, library: queue nav).
        commands.nextTrack.isEnabled = true
        commands.previousTrack.isEnabled = true

        // Scrubber (changePlaybackPosition): enabled for library tracks and for
        // books/episodes across the whole item (parity-1yf, as Android).
        // Live radio is seekable=false at the VLC level and must NOT advertise
        // scrubbing — it would confuse the lock-screen and CarPlay UI.
        commands.changePlaybackPosition.isEnabled = scrubbable

        log.log("RemoteCommands updated: changePlaybackPosition=\(scrubbable)", category: .remoteCommand)
    }

    /// Library tracks and books/episodes can be scrubbed; radio can't.
    nonisolated static func isScrubbable(_ source: PlaybackSource?) -> Bool {
        switch source {
        case .library, .audiobook: return true
        case .radio, .none: return false
        }
    }

    private func register(
        _ command: RemoteCommandHandle,
        handler: @escaping (_ positionTime: Double?) -> MPRemoteCommandHandlerStatus
    ) {
        registrations.append((command, command.addTarget(action: handler)))
    }
}
