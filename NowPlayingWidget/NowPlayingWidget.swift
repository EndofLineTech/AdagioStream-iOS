import SwiftUI
import WidgetKit

@main
struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: NowPlayingSnapshot.widgetKind, provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(snapshot: entry.snapshot)
        }
        .configurationDisplayName("Now Playing")
        .description("Shows currently playing channel and playback controls")
        .supportedFamilies([.systemMedium])
    }
}

struct NowPlayingEntry: TimelineEntry {
    let date = Date()
    let snapshot: NowPlayingSnapshot

    static let sample = NowPlayingEntry(snapshot: NowPlayingSnapshot(title: "BBC Radio 4", status: "Playing", isPlaying: true))
}

/// One entry that never expires: the app asks for a reload when something changes.
struct NowPlayingProvider: TimelineProvider {
    private var current: NowPlayingEntry {
        NowPlayingEntry(snapshot: NowPlayingSnapshot.load(from: NowPlayingSnapshot.appGroupURL) ?? .notPlaying)
    }

    func placeholder(in context: Context) -> NowPlayingEntry { .sample }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(context.isPreview ? .sample : current)
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        completion(Timeline(entries: [current], policy: .never))
    }
}

struct NowPlayingWidgetView: View {
    let snapshot: NowPlayingSnapshot
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .title) private var scaledButtonSize: CGFloat = 44

    private var buttonSize: CGFloat { min(scaledButtonSize, 60) }

    var body: some View {
        HStack(spacing: 12) {
            // One VoiceOver element. A tap on it, or on any free space, opens the app.
            HStack(spacing: 12) {
                // The largest text needs the width, or the name is cut to a few letters.
                if !textSize.isAccessibilitySize {
                    artwork
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(snapshot.displayTitle)
                        .font(.headline)
                        .widgetAccentable()
                    if !snapshot.status.isEmpty {
                        Text(snapshot.status)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(textSize.isAccessibilitySize ? 0.6 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(snapshot.spokenText)

            Button(intent: WidgetPlayPauseIntent(play: !snapshot.isPlaying)) {
                Image(systemName: snapshot.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .resizable()
                    .frame(width: buttonSize, height: buttonSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .widgetAccentable()
            .accessibilityLabel(snapshot.isPlaying ? "Pause" : "Play")
        }
        .containerBackground(.background, for: .widget)
    }

    @ViewBuilder private var artwork: some View {
        let image = snapshot.artwork.flatMap(UIImage.init(data:)).map(Image.init(uiImage:)) ?? Image("WidgetAppIcon")
        if #available(iOS 18.0, *) {
            // Tinted home screens would otherwise flatten a cover to a plain square.
            image.resizable().widgetAccentedRenderingMode(.fullColor)
        } else {
            image.resizable()
        }
    }
}
