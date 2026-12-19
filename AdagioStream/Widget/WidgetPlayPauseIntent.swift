import AppIntents

/// The widget's button. An `AudioPlaybackIntent` runs in the app's process, which
/// the system starts in the background when the app is closed. It carries what the
/// button said, so a widget left on `Playing` by a force-quit can't start playback
/// with its Pause button.
/// Compiled into the app and the widget.
struct WidgetPlayPauseIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play or Pause"
    static let isDiscoverable = false

    @Parameter(title: "Play")
    var play: Bool

    init() {}
    init(play: Bool) { self.play = play }

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await WidgetPlayback.shared.perform(play: play)
        #endif
        return .result()
    }
}
