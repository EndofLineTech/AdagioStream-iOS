import SwiftUI

struct MiniPlayerView: View {
    @EnvironmentObject var audioPlayer: AudioPlayerService
    @EnvironmentObject var sxmService: SXMMetadataService
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showNowPlaying = false
    @AppStorage(SXMSportsPriority.defaultsKey) private var preferScores = true

    private var logoSize: CGFloat { sizeClass == .regular ? 44 : 36 }
    private var logoRadius: CGFloat { sizeClass == .regular ? 8 : 6 }
    private var buttonSize: CGFloat { sizeClass == .regular ? 48 : 44 }

    /// beads_mobilemusic-via1: chosen during a call.
    private var startsAfterCallLine: some View {
        Text(AudioPlayerService.startsAfterCallText)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    var body: some View {
        HStack(spacing: 12) {
            // Item artwork + info — tapping opens full player
            Button {
                showNowPlaying = true
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        // d6q.2: for library tracks, render artwork from nowPlaying.artworkURL
                        // (populated by the track's cover-art fetch in play(track:via:)).
                        // For radio, keep existing SXM cover-art → channel logo priority.
                        if audioPlayer.currentAudiobook != nil, let artworkURL = audioPlayer.nowPlayingArtworkURL {
                            // yu8.4: audiobook cover.
                            RetryableAsyncImage(url: artworkURL, width: logoSize, height: logoSize, cornerRadius: logoRadius, persistent: true)
                        } else if audioPlayer.currentAudiobook != nil {
                            Image(systemName: "book.closed")
                                .frame(width: logoSize, height: logoSize)
                                .foregroundStyle(.secondary)
                        } else if let item = audioPlayer.nowPlaying, !item.isLiveStream,
                           let artworkURL = audioPlayer.nowPlayingArtworkURL {
                            RetryableAsyncImage(url: artworkURL, width: logoSize, height: logoSize, cornerRadius: logoRadius, persistent: false)
                        } else if settingsViewModel.settings.artworkDisplayMode == .coverArt,
                           let track = sxmService.currentTrack, let artworkURL = track.artworkURL {
                            RetryableAsyncImage(url: artworkURL, width: logoSize, height: logoSize, cornerRadius: logoRadius, persistent: false)
                        } else if let logoURL = audioPlayer.currentChannel?.logoURL {
                            RetryableAsyncImage(url: logoURL, width: logoSize, height: logoSize, cornerRadius: logoRadius)
                        } else {
                            Image(systemName: audioPlayer.nowPlaying?.isLiveStream == false ? "music.note" : "radio")
                                .frame(width: logoSize, height: logoSize)
                                .foregroundStyle(.secondary)
                        }

                        if audioPlayer.isBuffering {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(.ultraThinMaterial)
                                .frame(width: logoSize, height: logoSize)
                            ProgressView()
                                .controlSize(.small)
                        }
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        // yu8.4: audiobook — chapter title primary, book title secondary.
                        if let book = audioPlayer.currentAudiobook {
                            Text(audioPlayer.currentChapter?.title ?? book.title)
                                .font(.subheadline)
                                .fontWeight(.medium)
                                .lineLimit(1)
                            if let error = audioPlayer.error {
                                // evf: a failed audiobook must say so, like j41.
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .lineLimit(1)
                            } else if audioPlayer.startsAfterCall {
                                startsAfterCallLine
                            } else {
                                Text(book.title)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        } else {
                        // d6q.2: use nowPlaying.displayTitle for both radio and library.
                        Text(audioPlayer.nowPlaying?.displayTitle ?? "")
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        // Library track: show the threaded artist name (bug hzl).
                        if let item = audioPlayer.nowPlaying, !item.isLiveStream {
                            if let error = audioPlayer.error {
                                // j41: a failed library track must say so, not
                                // keep showing the artist line.
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .lineLimit(1)
                            } else if audioPlayer.startsAfterCall {
                                startsAfterCallLine
                            } else if let subtitle = audioPlayer.nowPlayingSubtitle, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        } else if audioPlayer.startsAfterCall {
                            startsAfterCallLine
                        } else if audioPlayer.timeShiftStatus != nil {
                            // Paused, interrupted or behind live: outranks song and
                            // score lines. The LIVE button is a sibling control in
                            // the top-level HStack (uxd.2, see below).
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(audioPlayer.isTimeShifted ? Color.orange : .secondary)
                                    .frame(width: 6, height: 6)
                                Text(audioPlayer.statusText)
                                    .font(.caption)
                                    .foregroundStyle(audioPlayer.isTimeShifted ? Color.orange : .secondary)
                                    .lineLimit(1)
                                    .accessibilityLabel(audioPlayer.spokenStatusText)
                            }
                        } else if let track = sxmService.currentTrack,
                                  !SXMSportsPriority.gameOutranksTrack(audioPlayer.currentChannel.flatMap({ ESPNScoreService.shared.gamesByChannel[$0.id] }), preferScores: preferScores) {
                            // Radio: SXM now-playing metadata (yields to a live game when preferScores)
                            Text("\(track.artistDisplay) — \(track.title)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if let game = audioPlayer.currentChannel.flatMap({ ESPNScoreService.shared.gamesByChannel[$0.id] }) {
                            Text(game.displayText)
                                .font(.caption)
                                .foregroundStyle(game.state == .live ? .primary : .secondary)
                                .lineLimit(1)
                        } else if let streamTitle = audioPlayer.streamTitle {
                            Text("\(audioPlayer.streamArtist.map { "\($0) — " } ?? "")\(streamTitle)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if let error = audioPlayer.error {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineLimit(1)
                        } else if !audioPlayer.statusText.isEmpty {
                            HStack(spacing: 4) {
                                Text(audioPlayer.statusText)
                                    .font(.caption)
                                    .foregroundStyle(audioPlayer.isBuffering ? .orange : .secondary)
                                if let start = audioPlayer.listeningStartDate {
                                    HStack(spacing: 0) {
                                        Text("\u{00B7} ")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(start.addingTimeInterval(-audioPlayer.accumulatedListeningTime), style: .timer)
                                            .font(.caption)
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        } // end non-audiobook branch
                    }

                    Spacer()
                    SleepTimerGlyph(runner: audioPlayer.sleepTimer)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // uxd.2: LIVE button — sibling of the info-column Button (was
            // nested inside its label, which made tap routing unreliable).
            // 44pt min hit area; the visual pill itself stays small.
            if audioPlayer.isTimeShifted {
                Button {
                    audioPlayer.skipToLive()
                } label: {
                    Text("LIVE")
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(.red))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Jump to live")
                .accessibilityHint("Skips ahead to the live broadcast")
            }

            // Play/Pause button
            Button {
                audioPlayer.togglePlayPause(fromApp: true)
            } label: {
                Image(systemName: audioPlayer.buttonPauses ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: buttonSize, height: buttonSize)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(audioPlayer.buttonPauses ? "Pause" : "Play")

            // Stop button
            Button {
                audioPlayer.stopFromUser()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: buttonSize, height: buttonSize)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop")
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .hoverEffect(.highlight)
        .glassBackground()
        .glassContainer()
        // d6q.6: 2pt determinate progress hairline for library tracks only.
        // Radio mini-player is unchanged (isLiveStream == true, so no hairline).
        .overlay(alignment: .bottom) {
            if let item = audioPlayer.nowPlaying, !item.isLiveStream,
               let duration = audioPlayer.trackDuration, duration > 0 {
                GeometryReader { geo in
                    let fraction = min(1.0, max(0.0, audioPlayer.trackElapsed / duration))
                    Rectangle()
                        .fill(.tint.opacity(0.7))
                        .frame(width: geo.size.width * fraction, height: 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 2)
                .accessibilityHidden(true)
            }
        }
        .sheet(isPresented: $showNowPlaying) {
            NowPlayingView()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
    }

}

extension View {
    /// A toast (time-shift spec §7, sleep timer spec §7). AudioPlayerService
    /// sets it for 3 s and posts the VoiceOver announcement, so the view itself
    /// is hidden.
    func toast(_ message: String?) -> some View {
        overlay(alignment: .top) {
            if let message {
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                    .padding(.horizontal)
                    .padding(.top, 56)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .animation(.default, value: message)
    }
}
