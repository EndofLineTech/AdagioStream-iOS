import SwiftUI

/// Pure selection logic for the Program Guide screen (beads_mobilemusic-kev9).
enum GuideSelection {
    static let maxNext = 3

    /// Current: first entry with `start <= now < end`. Next: the first three
    /// entries with `start > now`, by start time.
    static func programs(from entries: [EPGEntry]?, at now: Date) -> (current: EPGEntry?, next: [EPGEntry]) {
        guard let entries else { return (nil, []) }
        let current = entries.first { $0.start <= now && now < $0.end }
        let next = entries.filter { $0.start > now }.sorted { $0.start < $1.start }.prefix(maxNext)
        return (current, Array(next))
    }

    /// Channels handed to the player on tap: the tapped section's own channels,
    /// not a lookup by group name (which fails in By Provider / By Source modes).
    static func playbackQueue(for group: ChannelGroup) -> [Channel] {
        group.channels
    }

    static func accessibilityLabel(channelName: String, current: EPGEntry?, next: [EPGEntry]) -> String {
        var parts = [channelName]
        if let current {
            parts.append("now \(current.title)")
            parts.append("\(current.start.shortTimeString) to \(current.end.shortTimeString)")
        } else {
            parts.append("No program data")
        }
        if !next.isEmpty {
            parts.append("up next \(next.map(\.title).joined(separator: ", "))")
        }
        return parts.joined(separator: ", ")
    }
}

/// One vertical list, a section per visible group in Live's order. Rows are
/// built lazily by `List`, and each visible row owns its 30 s clock, so ticks
/// only re-evaluate what is on screen.
struct GuideView: View {
    @EnvironmentObject var providerManager: ProviderManager
    @EnvironmentObject var audioPlayer: AudioPlayerService
    @Environment(\.dismiss) private var dismiss

    private var emptyState: ChannelListEmptyState? {
        ChannelListEmptyState.resolve(
            channelCount: providerManager.channels.count,
            groupCount: providerManager.allGroupCounts.count,
            providerCount: providerManager.providers.count,
            loadFailed: providerManager.channelLoadError != nil
        )
    }

    var body: some View {
        Group {
            if providerManager.isLoading && providerManager.channels.isEmpty {
                VStack(spacing: 16) {
                    ProgressView().controlSize(.large)
                    Text("Loading channels...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else if providerManager.sortedVisibleGroups.isEmpty {
                if emptyState == .allGroupsHidden {
                    EmptyStateView(
                        title: "All Groups Hidden",
                        systemImage: "eye.slash",
                        description: "Enable groups in Settings → Groups to see channels here."
                    )
                } else {
                    EmptyStateView(
                        title: "No channels available",
                        systemImage: "calendar"
                    )
                }
            } else {
                List {
                    ForEach(providerManager.sortedVisibleGroups) { group in
                        Section {
                            ForEach(group.channels.rows) { row in
                                let channel = row.channel
                                GuideRow(channel: channel) {
                                    audioPlayer.channels = GuideSelection.playbackQueue(for: group)
                                    audioPlayer.play(channel: channel)
                                    dismiss()
                                }
                                .listRowInsets(EdgeInsets())
                            }
                        } header: {
                            Text(group.name)
                                .font(.subheadline)
                                .fontWeight(.semibold)
                                .textCase(.none)
                                .accessibilityAddTraits(.isHeader)
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("Program Guide")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct GuideRow: View {
    let channel: Channel
    let onTap: () -> Void

    @EnvironmentObject var providerManager: ProviderManager
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var logoSize: CGFloat { sizeClass == .regular ? 52 : 40 }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let programs = GuideSelection.programs(
                from: providerManager.epgData.entries(for: channel),
                at: context.date
            )
            Button(action: onTap) {
                HStack(alignment: .top, spacing: 12) {
                    logo
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(channel.name)
                            .font(.body)
                            .foregroundStyle(.primary)
                        if let current = programs.current {
                            HStack(spacing: 6) {
                                Text("\(current.start.shortTimeString) - \(current.end.shortTimeString)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                LiveBadge()
                            }
                            Text(current.title)
                                .font(.subheadline)
                                .fontWeight(.semibold)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            if let description = current.description {
                                Text(description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                        } else {
                            Text("No program data")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !programs.next.isEmpty {
                            Text("Up next: \(programs.next.map(\.title).joined(separator: ", "))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                // Row insets are zeroed at the call site and re-applied here so the
                // whole row, side insets included, is inside the button's hit area.
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(GuideSelection.accessibilityLabel(
                channelName: channel.name, current: programs.current, next: programs.next
            ))
            .accessibilityHint("Double tap to listen")
        }
    }

    @ViewBuilder private var logo: some View {
        if let logoURL = channel.logoURL {
            RetryableAsyncImage(url: logoURL, width: logoSize, height: logoSize, cornerRadius: sizeClass == .regular ? 10 : 8)
        } else {
            Image(systemName: "radio")
                .frame(width: logoSize, height: logoSize)
                .foregroundStyle(.secondary)
        }
    }
}
