import SwiftUI

/// Formats a time interval as mm:ss. Shared by `NowPlayingView` and
/// `UpNextView` (elapsed/remaining time, not a full track duration —
/// see `Int.durationString` for the h:mm:ss track-duration formatter).
private func formatTime(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded()))
    return String(format: "%d:%02d", s / 60, s % 60)
}

struct NowPlayingView: View {
    @EnvironmentObject var audioPlayer: AudioPlayerService
    @EnvironmentObject var providerManager: ProviderManager
    @EnvironmentObject var sxmService: SXMMetadataService
    @EnvironmentObject var savedSongsManager: SavedSongsManager
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass

    // d6q.6: seek bar scrub state — local @State so the slider doesn't fight the 0.5s timer
    @State private var scrubValue: Double = 0.0
    @State private var isScrubbing: Bool = false
    // d6q.6: up-next queue sheet
    @State private var showUpNext: Bool = false
    @State private var showChapters: Bool = false
    @State private var refused: String?
    @AppStorage(SXMSportsPriority.defaultsKey) private var preferScores = true

    private var artworkSize: CGFloat { sizeClass == .regular ? 300 : 200 }
    private var artworkRadius: CGFloat { sizeClass == .regular ? 24 : 20 }
    private var playButtonSize: CGFloat { sizeClass == .regular ? 80 : 64 }
    private var controlSpacing: CGFloat { sizeClass == .regular ? 56 : 40 }

    /// True when a library (non-live-stream) track is playing.
    private var isLibraryMode: Bool {
        if let item = audioPlayer.nowPlaying { return !item.isLiveStream }
        return false
    }

    /// True when an Audiobookshelf book is playing (yu8.4). Since uxa.1,
    /// `audioPlayer.nowPlaying` DOES return the book (PlaybackSource's
    /// `.audiobook` case) — this is NOT a "no nowPlaying item" gate. It exists
    /// because `NowPlayingItem` doesn't carry audiobook-only state (chapter,
    /// book-global time), so this view still needs its own dedicated surface:
    /// chapter title, book-global seek bar, chapter skip.
    private var isAudiobookMode: Bool { audioPlayer.currentAudiobook != nil }

    var body: some View {
        NavigationStack {
            // Scrolls only when it doesn't fit, as with large text.
            GeometryReader { page in
                ScrollView {
                    VStack(spacing: 32) {
                        Spacer()

                        // Artwork — library tracks render from nowPlayingArtworkURL (the
                        // authed cover-art URL resolved at track start), with a music-note
                        // placeholder when the track has none — never the radio icon.
                        // Radio keeps the existing SXM cover-art → channel-logo priority.
                        if isAudiobookMode {
                            if let url = audioPlayer.nowPlayingArtworkURL {
                                RetryableAsyncImage(url: url, width: artworkSize, height: artworkSize, cornerRadius: artworkRadius, persistent: true)
                                    .shadow(radius: 10)
                                    .id(audioPlayer.currentAudiobook?.id)
                            } else {
                                audiobookPlaceholder
                            }
                        } else if let item = audioPlayer.nowPlaying, !item.isLiveStream {
                            if let artworkURL = audioPlayer.nowPlayingArtworkURL {
                                RetryableAsyncImage(url: artworkURL, width: artworkSize, height: artworkSize, cornerRadius: artworkRadius, persistent: false)
                                    .shadow(radius: 10)
                                    .id(item.displayTitle)
                            } else {
                                trackPlaceholder
                            }
                        } else if settingsViewModel.settings.artworkDisplayMode == .coverArt,
                           let track = sxmService.currentTrack, let artworkURL = track.artworkURL {
                            RetryableAsyncImage(url: artworkURL, width: artworkSize, height: artworkSize, cornerRadius: artworkRadius, persistent: false)
                                .shadow(radius: 10)
                                .id(track.id)
                        } else if let logoURL = audioPlayer.currentChannel?.logoURL {
                            RetryableAsyncImage(url: logoURL, width: artworkSize, height: artworkSize, cornerRadius: artworkRadius)
                                .shadow(radius: 10)
                                .id(audioPlayer.currentChannel?.id)
                        } else {
                            channelPlaceholder
                        }

                        // Track / channel info
                        VStack(spacing: 8) {
                            if isAudiobookMode {
                                // yu8.4: chapter title primary, book title + author secondary.
                                Text(audioPlayer.currentChapter?.title ?? audioPlayer.currentAudiobook?.title ?? "Audiobook")
                                    .font(.title2)
                                    .fontWeight(.bold)
                                    .multilineTextAlignment(.center)
                                Text(audioPlayer.currentAudiobook?.title ?? "")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                if let author = audioPlayer.currentAudiobook?.author, !author.isEmpty {
                                    Text(author)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } else if let item = audioPlayer.nowPlaying, !item.isLiveStream {
                                Text(item.displayTitle)
                                    .font(.title2)
                                    .fontWeight(.bold)
                                    .multilineTextAlignment(.center)
                                // bug hzl: threaded artist name, not the opaque artistId.
                                if let subtitle = audioPlayer.nowPlayingSubtitle, !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                // Radio mode — unchanged behaviour.
                                Text(audioPlayer.currentChannel?.name ?? "Not Playing")
                                    .font(.title2)
                                    .fontWeight(.bold)
                                    .multilineTextAlignment(.center)

                                if let track = sxmService.currentTrack,
                                   !SXMSportsPriority.gameOutranksTrack(currentGame, preferScores: preferScores) {
                                    Text(track.title)
                                        .font(.headline)
                                        .multilineTextAlignment(.center)
                                    Text(track.artistDisplay)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                } else if let game = currentGame {
                                    Text(game.nowPlayingTitle)
                                        .font(.headline)
                                        .multilineTextAlignment(.center)
                                    Text(game.nowPlayingSubtitle)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                } else if let streamTitle = audioPlayer.streamTitle {
                                    Text(streamTitle)
                                        .font(.headline)
                                        .multilineTextAlignment(.center)
                                    if let streamArtist = audioPlayer.streamArtist {
                                        Text(streamArtist)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }
                                } else {
                                    Text(audioPlayer.currentChannel?.group ?? "")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)

                                    if let epg = currentEPG {
                                        Text(epg.title)
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                            .padding(.top, 4)
                                    }
                                }
                            }
                        }

                        // d6q.6: Seek bar — library only; radio keeps the LIVE status (no seek bar)
                        if isAudiobookMode {
                            audiobookSeekBar
                        } else if isLibraryMode {
                            librarySeekBar
                        }

                        // Playback controls
                        if isAudiobookMode {
                            audiobookTransportControls
                            VStack(spacing: 8) {
                                playbackSpeedMenu
                                SleepTimerMenu(runner: audioPlayer.sleepTimer)
                            }
                        } else if isLibraryMode {
                            libraryTransportControls
                        } else {
                            radioTransportControls
                        }
                        if !isAudiobookMode {
                            SleepTimerMenu(runner: audioPlayer.sleepTimer)
                        }

                        // Status info
                        if audioPlayer.startsAfterCall {
                            Text(AudioPlayerService.startsAfterCallText)  // beads_mobilemusic-via1
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.top, 8)
                        } else if audioPlayer.isTimeShifted {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(.orange)
                                    .frame(width: 8, height: 8)
                                Text(audioPlayer.statusText)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .accessibilityLabel(audioPlayer.spokenStatusText)
                                Button {
                                    audioPlayer.skipToLive()
                                } label: {
                                    Text("LIVE")
                                        .font(.caption.bold())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(.red))
                                        // uxd.2: 44pt min hit area — the pill itself stays small.
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Jump to live")
                                .accessibilityHint("Skips ahead to the live broadcast")
                            }
                            .padding(.top, 8)
                        } else if !audioPlayer.statusText.isEmpty {
                            HStack(spacing: 6) {
                                if audioPlayer.isBuffering {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Circle()
                                        .fill(audioPlayer.timeShiftStatus == nil ? Color.green : .secondary)
                                        .frame(width: 8, height: 8)
                                }
                                Text(audioPlayer.statusText)
                                    .font(.caption)
                                    .foregroundStyle(audioPlayer.isBuffering ? .orange : .secondary)
                            }
                            .padding(.top, 8)
                        }

                        // Listening timer
                        if let start = audioPlayer.listeningStartDate {
                            Text(start.addingTimeInterval(-audioPlayer.accumulatedListeningTime), style: .timer)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }

                        if let error = audioPlayer.error {
                            VStack(spacing: 8) {
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                if let channel = audioPlayer.currentChannel {
                                    Button {
                                        audioPlayer.play(channel: channel)
                                    } label: {
                                        Label("Retry", systemImage: "arrow.clockwise")
                                            .font(.caption)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.top, 8)
                        }

                        Spacer()
                    }
                    .padding()
                    .frame(maxWidth: .infinity, minHeight: page.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .navigationTitle("Now Playing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let track = sxmService.currentTrack {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            savedSongsManager.toggleSave(track: track, channel: audioPlayer.currentChannel)
                            refused = savedSongsManager.refusedMessage
                        } label: {
                            Image(systemName: savedSongsManager.isSaved(trackID: track.id) ? "heart.fill" : "heart")
                                .foregroundStyle(savedSongsManager.isSaved(trackID: track.id) ? .red : .secondary)
                        }
                        .accessibilityLabel(savedSongsManager.isSaved(trackID: track.id) ? "Remove from Loved" : "Love")
                        .accessibilityValue(savedSongsManager.isSaved(trackID: track.id) ? "Loved" : "Not loved")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 16) {
                        // d6q.6: Up Next button — library only
                        if isLibraryMode && !audioPlayer.currentLibraryQueue.isEmpty {
                            Button {
                                showUpNext = true
                            } label: {
                                Image(systemName: "list.bullet")
                                    .accessibilityLabel("Up Next")
                            }
                        }
                        // parity-3t0: book chapter list (Android AudiobookNowPlayingSheet);
                        // same slot and glyph as Up Next. Disabled without chapters (podcasts).
                        if isAudiobookMode {
                            Button {
                                showChapters = true
                            } label: {
                                Image(systemName: "list.bullet")
                                    .accessibilityLabel("Chapters")
                            }
                            .disabled(audiobookChapters.isEmpty)
                        }
                        // uxd.2: was forced to 24x24 (well under the 44pt minimum
                        // tap target); the picker's own glyph is intrinsically
                        // sized, so growing the frame only enlarges the hit area.
                        AirPlayRoutePickerView()
                            .frame(width: 44, height: 44)
                        Button("Done") { dismiss() }
                    }
                }
            }
        }
        .toast(audioPlayer.toast)
        .messageAlert("Loved Songs Not Changed", $refused)
        .messageAlert("Loved Songs Not Saved", $savedSongsManager.saveError)
        // d6q.6: Up-next queue sheet
        .sheet(isPresented: $showUpNext) {
            UpNextView()
        }
        .sheet(isPresented: $showChapters) {
            AudiobookChaptersView()
        }
        // d6q.6: keep scrubValue in sync with trackElapsed while not scrubbing
        .onChange(of: audioPlayer.trackElapsed) { _, newElapsed in
            if !isScrubbing { scrubValue = newElapsed }
        }
        // yu8.4 / 4xw.3: sync the audiobook scrubber. In chapter mode the slider
        // is chapter-relative, so track (global - chapterStart); otherwise it
        // tracks the whole-book global position.
        .onChange(of: audioPlayer.audiobookGlobalTime) { _, newElapsed in
            if !isScrubbing && isAudiobookMode {
                if let ch = audioPlayer.currentChapter {
                    scrubValue = max(0, newElapsed - ch.start)
                } else {
                    scrubValue = newElapsed
                }
            }
        }
        // Self-dismiss when playback ends (user stop, or CarPlay disconnect
        // calling stop()). The presenting MiniPlayerView is removed from the
        // hierarchy at the same moment, which would otherwise orphan this sheet
        // and leave the "play interface" up on the phone (bd tpu).
        // d6q.2: for library tracks, currentChannel is intentionally nil, so
        // the original "dismiss on channel=nil" logic would fire incorrectly.
        // Instead observe isActiveSession via isPlaying+isBuffering: after stop()
        // both are false AND nowPlayingActive becomes false.
        .onChange(of: audioPlayer.currentChannel?.id) { _, newID in
            // Radio: dismiss when channel clears (stop() or CarPlay disconnect).
            if newID == nil && !audioPlayer.isPlaying && !audioPlayer.isBuffering {
                dismiss()
            }
        }
        .onChange(of: audioPlayer.isPlaying) { _, _ in
            // Library: dismiss when stopped (isPlaying=false, isBuffering=false,
            // and no channel or track is set). Guard on currentAudiobook so a
            // *paused* audiobook (which has no nowPlaying item) isn't dismissed.
            if !audioPlayer.isPlaying && !audioPlayer.isBuffering
                && audioPlayer.currentChannel == nil
                && audioPlayer.nowPlaying == nil
                && audioPlayer.currentAudiobook == nil {
                dismiss()
            }
        }
        // yu8.4: dismiss when the audiobook is stopped (currentAudiobook clears).
        .onChange(of: audioPlayer.currentAudiobook?.id) { _, newID in
            if newID == nil && audioPlayer.nowPlaying == nil && audioPlayer.currentChannel == nil {
                dismiss()
            }
        }
    }

    // MARK: - d6q.6: Library seek bar

    @ViewBuilder
    private var librarySeekBar: some View {
        let duration = audioPlayer.trackDuration ?? 1.0
        let displayElapsed = isScrubbing ? scrubValue : audioPlayer.trackElapsed

        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { isScrubbing ? scrubValue : audioPlayer.trackElapsed },
                    set: { newVal in
                        scrubValue = newVal
                        isScrubbing = true
                    }
                ),
                in: 0...max(duration, 1.0)
            ) {
                Text("Playback position")
            } minimumValueLabel: {
                Text(formatTime(displayElapsed))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } maximumValueLabel: {
                Text(audioPlayer.trackDuration.map(formatTime) ?? "--:--")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } onEditingChanged: { editing in
                isScrubbing = editing
                if !editing {
                    // Commit seek on drag release
                    audioPlayer.seek(to: scrubValue)
                }
            }
            .accessibilityLabel("Seek")
            .accessibilityValue("\(Int(displayElapsed)) of \(Int(duration)) seconds")
            .accessibilityAdjustableAction { direction in
                let step: Double = 10.0
                switch direction {
                case .increment: audioPlayer.seek(to: min(audioPlayer.trackElapsed + step, duration))
                case .decrement: audioPlayer.seek(to: max(audioPlayer.trackElapsed - step, 0))
                @unknown default: break
                }
            }
        }
        .padding(.horizontal)
    }

    // MARK: - d6q.6: Library transport controls (prev/play-pause/next + shuffle + repeat)

    @ViewBuilder
    private var libraryTransportControls: some View {
        VStack(spacing: 20) {
            // Main transport row
            HStack(spacing: controlSpacing) {
                Button {
                    audioPlayer.playPreviousInQueue()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.title)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous track")

                Button {
                    audioPlayer.togglePlayPause(fromApp: true)
                } label: {
                    Image(systemName: audioPlayer.buttonPauses ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: playButtonSize))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(audioPlayer.buttonPauses ? "Pause" : "Play")

                Button {
                    audioPlayer.playNextInQueue()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.title)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next track")
            }
            .foregroundStyle(.primary)
            .glassContainer()

            // Shuffle + Repeat row
            HStack(spacing: 40) {
                shuffleButton
                repeatButton
            }
        }
    }

    // MARK: - Audiobook seek bar + transport (yu8.4)

    @ViewBuilder
    private var audiobookSeekBar: some View {
        // 4xw.3: when the book has chapters, the scrubber + time are
        // CHAPTER-relative (elapsed/duration within the current chapter) and
        // scrubbing seeks within that chapter; a non-chaptered book keeps the
        // whole-book global scrubber. Reaching a chapter end just clamps — the
        // prev/next-chapter transport handles crossing chapters.
        let chapter = audioPlayer.currentChapter
        let duration = chapter?.duration ?? audioPlayer.audiobookDuration ?? 1.0
        // Live position within the scope (chapter or whole book).
        let livePosition: Double = {
            let global = audioPlayer.audiobookGlobalTime
            guard let chapter else { return global }
            return min(max(0, global - chapter.start), max(chapter.duration, 0))
        }()
        let displayElapsed = isScrubbing ? scrubValue : livePosition

        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { isScrubbing ? scrubValue : livePosition },
                    set: { newVal in
                        scrubValue = newVal
                        isScrubbing = true
                    }
                ),
                in: 0...max(duration, 1.0)
            ) {
                Text("Playback position")
            } minimumValueLabel: {
                Text(formatTime(displayElapsed)).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
            } maximumValueLabel: {
                // A degenerate (zero-duration) chapter would print a misleading
                // "0:00" max; show "--:--" instead.
                Text(duration > 0 ? formatTime(duration) : "--:--")
                    .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
            } onEditingChanged: { editing in
                isScrubbing = editing
                if !editing {
                    // Convert the chapter-relative scrub value back to global.
                    let target = chapter.map { $0.start + scrubValue } ?? scrubValue
                    audioPlayer.seekAudiobook(toGlobal: target)
                }
            }
            .accessibilityLabel(chapter != nil ? "Seek within chapter" : "Seek audiobook")
            .accessibilityValue("\(Int(displayElapsed)) of \(Int(duration)) seconds")
            .accessibilityAdjustableAction { direction in
                // uxd.5: same pattern as librarySeekBar, but chapter-relative —
                // step within [0, duration] (the chapter's own bounds, or the
                // whole book when there's no current chapter), then convert
                // back to a global position for the actual seek.
                let step: Double = 10.0
                let newPosition: Double
                switch direction {
                case .increment: newPosition = min(livePosition + step, duration)
                case .decrement: newPosition = max(livePosition - step, 0)
                @unknown default: return
                }
                let target = chapter.map { $0.start + newPosition } ?? newPosition
                audioPlayer.seekAudiobook(toGlobal: target)
            }

            // beads_mobilemusic-3h6.8: the scrubber above is chapter-relative,
            // so whole-book position is otherwise invisible. Add a subtle
            // secondary line with book-level context. Only shown when the item
            // actually has chapters — same guard (`chapter != nil`) as the
            // chapter-relative scrubber above.
            if chapter != nil, let bookProgress = bookProgressCaption {
                Text(bookProgress)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
    }

    /// beads_mobilemusic-3h6.8: "Chapter X of Y • Zm left in book" caption for
    /// the chapter-relative seek bar. Reads the full chapter list off the
    /// active session's timeline (internal, same-module access — the session
    /// itself isn't published, only derived @Published fields are) to find the
    /// current chapter's 1-based index and total count. nil when there's no
    /// session, no current chapter, or the chapter isn't found in the list.
    private var bookProgressCaption: String? {
        guard let chapters = audioPlayer.audiobookSession?.timeline.chapters,
              !chapters.isEmpty,
              let currentChapter = audioPlayer.currentChapter,
              let index = chapters.firstIndex(where: { $0.id == currentChapter.id }) else {
            return nil
        }
        let position = "Chapter \(index + 1) of \(chapters.count)"
        guard let totalDuration = audioPlayer.audiobookDuration, totalDuration > 0 else {
            return position
        }
        let remaining = max(0, totalDuration - audioPlayer.audiobookGlobalTime)
        return "\(position) • \(Int(remaining.rounded()).durationString) left in book"
    }

    private var audiobookChapters: [AudiobookChapter] {
        audioPlayer.audiobookSession?.timeline.chapters ?? []
    }

    @ViewBuilder
    private var audiobookTransportControls: some View {
        HStack(spacing: controlSpacing) {
            Button { audioPlayer.skipToPreviousChapter() } label: {
                Image(systemName: "backward.end.fill").font(.title)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Previous chapter")

            Button { audioPlayer.togglePlayPause(fromApp: true) } label: {
                Image(systemName: audioPlayer.buttonPauses ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: playButtonSize))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(audioPlayer.buttonPauses ? "Pause" : "Play")

            Button { audioPlayer.skipToNextChapter() } label: {
                Image(systemName: "forward.end.fill").font(.title)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next chapter")

            // parity-3t0 (Android AudiobookNowPlayingSheet): stops the book. stop()
            // sends the last place first (endAudiobookSession), and the sheet
            // closes when currentAudiobook clears.
            Button { audioPlayer.stopFromUser() } label: {
                Image(systemName: "stop.fill").font(.title)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop")
        }
        .foregroundStyle(.primary)
        .glassContainer()
    }

    // MARK: - Playback speed (E2 / 72i.3 — supersedes bead alr; audiobooks + podcasts)

    /// Speed menu, Apple-Podcasts style: a button showing the current rate
    /// that opens a menu of step values. Shown for both audiobook and podcast
    /// episode playback — both populate `currentAudiobook`, so `isAudiobookMode`
    /// already covers the podcast case with no extra branch needed.
    @ViewBuilder
    private var playbackSpeedMenu: some View {
        Menu {
            ForEach(AudioPlayerService.playbackRateSteps, id: \.self) { step in
                Button {
                    audioPlayer.setPlaybackRate(step)
                } label: {
                    if step == AudioPlayerService.playbackRate {
                        Label(speedLabel(step), systemImage: "checkmark")
                    } else {
                        Text(speedLabel(step))
                    }
                }
            }
        } label: {
            Text(speedLabel(AudioPlayerService.playbackRate))
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color(.secondarySystemBackground)))
        }
        .accessibilityLabel("Playback speed")
        .accessibilityValue(speedLabel(AudioPlayerService.playbackRate))
    }

    private func speedLabel(_ rate: Float) -> String {
        rate == rate.rounded() ? "\(Int(rate))x" : String(format: "%gx", rate)
    }

    private var audiobookPlaceholder: some View {
        RoundedRectangle(cornerRadius: artworkRadius)
            .fill(Color(.secondarySystemBackground))
            .frame(width: artworkSize, height: artworkSize)
            .overlay(Image(systemName: "book.closed").font(.system(size: artworkSize * 0.3)).foregroundStyle(.secondary))
            .shadow(radius: 10)
    }

    // MARK: - Radio transport controls (unchanged from pre-d6q.6)

    @ViewBuilder
    private var radioTransportControls: some View {
        HStack(spacing: controlSpacing) {
            Button { audioPlayer.playPrevious() } label: {
                Image(systemName: "backward.fill")
                    .font(.title)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Previous channel")

            Button { audioPlayer.togglePlayPause(fromApp: true) } label: {
                Image(systemName: audioPlayer.buttonPauses ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: playButtonSize))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(audioPlayer.buttonPauses ? "Pause" : "Play")

            Button { audioPlayer.playNext() } label: {
                Image(systemName: "forward.fill")
                    .font(.title)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next channel")
        }
        .foregroundStyle(.primary)
        .glassContainer()
    }

    // MARK: - Shuffle button

    @ViewBuilder
    private var shuffleButton: some View {
        let isOn = audioPlayer.shuffleEnabled
        Button {
            audioPlayer.toggleShuffle()
        } label: {
            Image(systemName: "shuffle")
                .font(.title2)
                .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Shuffle")
        .accessibilityValue(isOn ? "on" : "off")
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }

    // MARK: - Repeat button

    @ViewBuilder
    private var repeatButton: some View {
        let mode = audioPlayer.repeatMode
        let isActive = mode != .off
        Button {
            audioPlayer.cycleRepeatMode()
        } label: {
            Image(systemName: repeatIconName(for: mode))
                .font(.title2)
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Repeat")
        .accessibilityValue(repeatAccessibilityValue(for: mode))
    }

    // MARK: - Helpers

    private func repeatIconName(for mode: RepeatMode) -> String {
        switch mode {
        case .off:  return "repeat"
        case .all:  return "repeat"
        case .one:  return "repeat.1"
        }
    }

    private func repeatAccessibilityValue(for mode: RepeatMode) -> String {
        switch mode {
        case .off:  return "off"
        case .all:  return "all"
        case .one:  return "one"
        }
    }


    private var channelPlaceholder: some View {
        RoundedRectangle(cornerRadius: artworkRadius)
            .fill(.quaternary)
            .frame(width: artworkSize, height: artworkSize)
            .overlay {
                Image(systemName: "radio")
                    .font(.system(size: artworkSize * 0.3))
                    .foregroundStyle(.secondary)
            }
    }

    /// Placeholder for a library track with no cover art — a music note rather
    /// than the radio icon used for channels.
    private var trackPlaceholder: some View {
        RoundedRectangle(cornerRadius: artworkRadius)
            .fill(.quaternary)
            .frame(width: artworkSize, height: artworkSize)
            .overlay {
                Image(systemName: "music.note")
                    .font(.system(size: artworkSize * 0.3))
                    .foregroundStyle(.secondary)
            }
    }

    private var currentGame: ESPNGameInfo? {
        guard let channelID = audioPlayer.currentChannel?.id else { return nil }
        return ESPNScoreService.shared.gamesByChannel[channelID]
    }

    private var currentEPG: EPGEntry? {
        guard let channel = audioPlayer.currentChannel else { return nil }
        return providerManager.epgData.entries(for: channel)?.first(where: \.isCurrentlyAiring)
    }
}

// MARK: - parity-3t0: book chapter list (Android AudiobookChapterListSheet)

struct AudiobookChaptersView: View {
    @EnvironmentObject var audioPlayer: AudioPlayerService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            let chapters = audioPlayer.audiobookSession?.timeline.chapters ?? []
            let currentID = audioPlayer.currentChapter?.id
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(chapters.enumerated()), id: \.element.id) { index, chapter in
                        let isCurrent = chapter.id == currentID
                        let start = Int(max(0, chapter.start)).durationString
                        Button {
                            audioPlayer.seekAudiobook(toGlobal: max(0, chapter.start))
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Text(chapter.listTitle(index: index))
                                    .lineLimit(2)
                                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                                Spacer()
                                Text(start)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(isCurrent ? Color.accentColor.opacity(0.08) : nil)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(chapter.listTitle(index: index)), starts at \(start)")
                        .accessibilityHint("Plays from this chapter")
                        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
                        .id(chapter.id)
                    }
                }
                // Opens on the current chapter, as on Android.
                .onAppear { if let currentID { proxy.scrollTo(currentID, anchor: .center) } }
            }
            .navigationTitle("Chapters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - d6q.6: Up-next queue view

struct UpNextView: View {
    @EnvironmentObject var audioPlayer: AudioPlayerService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            let queue = audioPlayer.currentLibraryQueue
            let currentIndex = audioPlayer.currentQueueIndex ?? 0

            List {
                if queue.isEmpty {
                    Text("Queue is empty")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(queue.enumerated()), id: \.element.id) { offset, track in
                        queueRow(track: track, index: offset, currentIndex: currentIndex)
                    }
                    // parity-xzb: no reorder while shuffle is on (as on Android).
                    .onMove(perform: audioPlayer.shuffleEnabled ? nil : { source, destination in
                        // List's onMove delivers indices relative to the section;
                        // translate to a single-item move (ForEach linearises the list).
                        guard let sourceIndex = source.first else { return }
                        // SwiftUI List delivers `destination` as the insertion index,
                        // which equals the final position when moving forward, or the
                        // position before the target row when moving backward.
                        // Adjust to match the "after remove, before insert" semantics
                        // used by moveQueueItem: destination > source means the item
                        // will land one position earlier in the final array, so subtract 1.
                        let dest = destination > sourceIndex ? destination - 1 : destination
                        audioPlayer.moveQueueItem(from: sourceIndex, to: dest)
                    })
                }
            }
            .navigationTitle("Up Next")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
                if !audioPlayer.shuffleEnabled {
                    ToolbarItem(placement: .topBarLeading) {
                        EditButton()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func queueRow(track: Track, index: Int, currentIndex: Int) -> some View {
        let isPlaying = index == currentIndex
        Button {
            if !isPlaying {
                audioPlayer.playQueueItem(at: index)
            }
        } label: {
            HStack(spacing: 12) {
                // Playing indicator
                if isPlaying {
                    Image(systemName: audioPlayer.isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                } else {
                    Text("\(index + 1)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.body)
                        .fontWeight(isPlaying ? .semibold : .regular)
                        .foregroundStyle(isPlaying ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                    if let subtitle = track.displaySubtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if let duration = track.duration {
                    Text(formatTime(Double(duration)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(track.title)\(isPlaying ? ", now playing" : ", track \(index + 1)")")
        .accessibilityHint(isPlaying ? "" : "Double tap to jump to this track")
    }

}
