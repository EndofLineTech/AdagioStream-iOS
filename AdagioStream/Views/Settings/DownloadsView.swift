// l31.2 — Downloads / offline-music storage management screen.
// l31.3 — Added playback: tap a track row to play it from disk.
//
// Shows completed tracks and audiobook/podcast copies in every status (nmco) with sizes, total storage
// consumed, per-item delete, and a "Clear All" action.
//
// DownloadRecord carries only the track ID (no title), because the downloads
// table has no foreign-key to tracks (intentional — survives library-cache wipes).
// If the track is still in the library cache, the title is looked up from
// NavidromeStore; otherwise the track ID is shown.
//
// Playback (l31.3): tapping a row calls AudioPlayerService.setQueue with all
// downloaded tracks starting at the tapped one.  When the full Track record is
// not in the library cache a minimal placeholder is constructed from the
// DownloadRecord so VLC can still resolve the local file URL.
//
// Surfaced from Settings via a "Downloads" NavigationLink.

#if canImport(UIKit)
import SwiftUI

struct DownloadsView: View {

    @EnvironmentObject private var downloadManager: DownloadManager
    @EnvironmentObject private var providerManager: ProviderManager
    @EnvironmentObject private var audioPlayer: AudioPlayerService
    @EnvironmentObject private var settingsViewModel: SettingsViewModel

    @State private var showClearAllConfirm = false
    @State private var trackTitles: [String: String] = [:]  // trackID → title
    @State private var resolvedTracks: [String: Track] = [:] // trackID → Track (cache or minimal)
    /// Bytes on disk, worked out off the main thread when what is downloaded changes (gjuk).
    @State private var storageUsed: Int64 = 0

    /// Changes when a download is added, finishes, fails or goes; not on progress or a saved place.
    private var storageKey: [String] {
        downloadManager.downloads.map { "\($0.id) \($0.status)" }
            + downloadManager.audiobookDownloads.map { "\($0.downloadKey) \($0.status) \($0.files.compactMap(\.localPath).count)" }
    }

    private var completedDownloads: [DownloadRecord] {
        downloadManager.downloads.filter { $0.status == .completed }
    }

    // MARK: - Audiobook / podcast downloads (E4 / 6b5.2)
    //
    // `audiobookDownloads` (GRDB `audiobook_downloads` table) holds BOTH books
    // and podcast episodes — an episode's id is namespaced
    // "ep#<showId>#<episodeId>" (`AudiobookDownloadRecord.isEpisodeDownload`),
    // so splitting on that flag distinguishes the two without a second table.
    // Purely additive to this view: the music-track section/state above is
    // completely untouched.

    /// Every book (or episode) copy in any status: queued, downloading, paused, failed or done,
    /// as Android's storage screen lists them (nmco, parity-qob). Music stays done-only, as there.
    static func listed(_ records: [AudiobookDownloadRecord], episodes: Bool) -> [AudiobookDownloadRecord] {
        records.filter { $0.isEpisodeDownload == episodes }
    }

    private var bookDownloads: [AudiobookDownloadRecord] { Self.listed(downloadManager.audiobookDownloads, episodes: false) }

    private var episodeDownloads: [AudiobookDownloadRecord] { Self.listed(downloadManager.audiobookDownloads, episodes: true) }

    /// Each copy's bytes on disk by `downloadKey`, worked out off the main thread with the total (nmco).
    @State private var copySizes: [String: Int64] = [:]

    /// Whose copy each book or episode is (5md7, Android #173). Every account's copies are listed;
    /// the accounts count as known only once read, as CarPlay's list, so none is called removed early.
    private func accountName(_ record: AudiobookDownloadRecord) -> String? {
        let known = providerManager.didHydrateProviders && providerManager.accountsProblem == nil
        return CarPlayTemplateManager.downloadAccountName(record.accountID, accounts: known ? providerManager.providers : nil)
    }

    var body: some View {
        List {
            // Offline mode toggle (l31.3)
            Section {
                Toggle(isOn: offlineModeBinding) {
                    Label("Offline Mode", systemImage: "wifi.slash")
                }
                .accessibilityLabel("Offline Mode")
                .accessibilityHint("Downloads only. Streaming a track that isn't downloaded still uses the network.")
            } footer: {
                Text("Downloads only. Streaming a track that isn't downloaded still uses the network.")
            }

            // Storage summary section
            Section {
                HStack {
                    Label("Storage Used", systemImage: "internaldrive")
                    Spacer()
                    Text(formattedBytes(storageUsed))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Storage used: \(formattedBytes(storageUsed))")
                }
                .accessibilityElement(children: .combine)
            }

            // Downloads list
            Section {
                if completedDownloads.isEmpty {
                    Text("No downloaded tracks")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("No downloaded tracks")
                } else {
                    ForEach(completedDownloads, id: \.id) { record in
                        DownloadedTrackRow(
                            record: record,
                            title: trackTitles[record.id],
                            artist: resolvedTracks[record.id]?.artist,
                            onPlay: {
                                playDownloads(startingAt: record.id)
                            },
                            onDelete: {
                                downloadManager.deleteDownload(trackID: record.id)
                            }
                        )
                    }
                }
            } header: {
                Text("Downloaded Tracks")
            }

            // Audiobook downloads (E4 / 6b5.2) — additive; music section above unchanged.
            if !bookDownloads.isEmpty {
                Section {
                    ForEach(bookDownloads, id: \.downloadKey) { record in
                        DownloadedAudiobookRow(record: record, account: accountName(record),
                                               size: copySizes[record.downloadKey].map(formattedBytes)) {
                            downloadManager.deleteDownload(record)
                        }
                    }
                } header: {
                    Text("Audiobooks")
                }
            }

            // Podcast episode downloads (E4 / 6b5.2) — shows show title + episode
            // title so an episode reads distinctly from an audiobook row.
            if !episodeDownloads.isEmpty {
                Section {
                    ForEach(episodeDownloads, id: \.downloadKey) { record in
                        DownloadedEpisodeRow(record: record, account: accountName(record),
                                             size: copySizes[record.downloadKey].map(formattedBytes)) {
                            downloadManager.deleteDownload(record)
                        }
                    }
                } header: {
                    Text("Podcasts")
                }
            }

            // Clear all
            if !completedDownloads.isEmpty {
                Section {
                    Button(role: .destructive) {
                        showClearAllConfirm = true
                    } label: {
                        Label("Clear All Downloads", systemImage: "trash")
                    }
                    .accessibilityLabel("Clear all downloads")
                    .accessibilityHint("Deletes all downloaded tracks from this device")
                }
            }
        }
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Clear All Downloads?",
            isPresented: $showClearAllConfirm,
            titleVisibility: .visible
        ) {
            Button("Clear All", role: .destructive) {
                downloadManager.clearAllDownloads()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will delete all downloaded tracks from this device. This cannot be undone.")
        }
        .task {
            resolveTrackTitles()
        }
        .onChange(of: downloadManager.downloads) { _, _ in
            resolveTrackTitles()
        }
        .task(id: storageKey) {
            let bytes = await downloadManager.totalDownloadedBytes()
            let sizes = await downloadManager.audiobookDownloadSizes()
            if !Task.isCancelled { storageUsed = bytes; copySizes = sizes }
        }
    }

    // MARK: - Offline mode binding

    private var offlineModeBinding: Binding<Bool> {
        Binding(
            get: { settingsViewModel.settings.offlineMode },
            set: { newValue in
                Task { await settingsViewModel.updateOfflineMode(newValue) }
            }
        )
    }

    // MARK: - Playback

    /// Builds a queue from all completed downloads and starts playing at the
    /// tapped track.  Resolves each track from the library cache; falls back to
    /// a minimal placeholder Track so VLC can still locate the local file.
    private func playDownloads(startingAt trackID: String) {
        guard let api = providerManager.subsonicAPI else { return }
        let downloads = completedDownloads
        guard !downloads.isEmpty else { return }

        // Build the full queue of Track objects.
        let queue = downloads.map { record in
            resolvedTracks[record.id] ?? minimalTrack(from: record)
        }

        // Find the index of the tapped track.
        let startIndex = downloads.firstIndex(where: { $0.id == trackID }) ?? 0
        audioPlayer.setQueue(queue, startIndex: startIndex, via: api)
    }

    // MARK: - Helpers

    /// Attempts to look up track titles and full Track records for completed
    /// download records from the NavidromeStore library cache.  Falls back
    /// gracefully when the cache does not have a matching track row.
    private func resolveTrackTitles() {
        let store = NavidromeStore.shared
        var titles: [String: String] = [:]
        var tracks: [String: Track] = [:]
        for record in completedDownloads {
            if let track = try? store.writer.read({ db in
                try Track.fetchOne(db, key: record.id)
            }) {
                titles[record.id] = track.title
                tracks[record.id] = track
            }
        }
        trackTitles = titles
        resolvedTracks = tracks
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - Minimal Track construction (l31.3)

/// Constructs a minimal `Track` placeholder from a `DownloadRecord` for tracks
/// that are no longer in the library cache.  The local file can still be
/// resolved by `DownloadManager.localFileURL(forTrackID:)` using the `id`.
/// All optional metadata fields are left nil; only `id` is strictly required
/// for local-first playback resolution.
public func minimalTrack(from record: DownloadRecord) -> Track {
    Track(
        id: record.id,
        albumId: "",
        artistId: "",
        title: "Unknown Track",  // placeholder until details are saved (never the internal ID)
        updatedAt: record.updatedAt
    )
}

// MARK: - Downloaded track row

private struct DownloadedTrackRow: View {
    let record: DownloadRecord
    let title: String?
    let artist: String?
    let onPlay: () -> Void
    let onDelete: () -> Void

    private var displayTitle: String {
        title ?? "Unknown Track"
    }

    private var fileSizeText: String? {
        guard let path = record.localPath,
              let size = DownloadManager.storedFileSize(atPath: path), size > 0
        else { return nil }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }

    var body: some View {
        Button(action: onPlay) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let artist, !artist.isEmpty {
                        Text(artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let size = fileSizeText {
                        Text(size)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.red)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete \(displayTitle)")
                .accessibilityHint("Removes this track from your device")
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(displayTitle)\(fileSizeText.map { ", \($0)" } ?? ""), downloaded")
        .accessibilityHint("Tap to play")
        .accessibilityAction(named: "Play") { onPlay() }
        .accessibilityAction(named: "Delete") { onDelete() }
    }
}

// MARK: - Downloaded audiobook / episode rows (E4 / 6b5.2)

/// One downloaded audiobook. No play action here (tapping into
/// AudiobookLibraryView already covers playback) — this screen is
/// manage/delete only, matching the storage-management scope of this view.
private struct DownloadedAudiobookRow: View {
    let record: AudiobookDownloadRecord
    let account: String?
    /// Bytes on disk, nil until worked out; shown for every status, as Android.
    let size: String?
    let onDelete: () -> Void

    /// Title and account: two accounts' copies of one book share a title.
    private var name: String { [record.title, account].compactMap { $0 }.joined(separator: ", ") }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "book.closed.fill")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title).font(.body).foregroundStyle(.primary).lineLimit(1)
                if let subtitle = CarPlayTemplateManager.storageSubtitle(record.author, account: account) {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let size { Text(size).font(.caption).foregroundStyle(.secondary) }
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
                    .foregroundStyle(.red)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete \(name)")
            .accessibilityHint("Removes this audiobook from your device")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name)\(size.map { ", \($0)" } ?? ""), audiobook")
        .accessibilityAction(named: "Delete", onDelete)
    }
}

/// One downloaded podcast episode — shows the SHOW title (in `record.author`,
/// set from `AudiobookDownloadRecord.forEpisode`'s `showTitle` param) above the
/// episode title, so it reads distinctly from an audiobook row at a glance.
private struct DownloadedEpisodeRow: View {
    let record: AudiobookDownloadRecord
    let account: String?
    /// Bytes on disk, nil until worked out; shown for every status, as Android.
    let size: String?
    let onDelete: () -> Void

    private var name: String { [record.title, account].compactMap { $0 }.joined(separator: ", ") }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "mic.fill")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let subtitle = CarPlayTemplateManager.storageSubtitle(record.author, account: account) {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(record.title).font(.body).foregroundStyle(.primary).lineLimit(2)
            }
            Spacer()
            if let size { Text(size).font(.caption).foregroundStyle(.secondary) }
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
                    .foregroundStyle(.red)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete \(name)")
            .accessibilityHint("Removes this episode from your device")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name)\(size.map { ", \($0)" } ?? ""), episode\(record.author.map { " of \($0)" } ?? "")")
        .accessibilityAction(named: "Delete", onDelete)
    }
}

// MARK: - Preview

#Preview {
    NavigationStack {
        DownloadsView()
    }
    .environmentObject(DownloadManager.shared)
    .environmentObject(ProviderManager())
    .environmentObject(AudioPlayerService.shared)
    .environmentObject(SettingsViewModel(audioPlayer: AudioPlayerService.shared))
}
#endif // canImport(UIKit)
