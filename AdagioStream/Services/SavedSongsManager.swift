import Combine
import Foundation

@MainActor
public final class SavedSongsManager: ObservableObject {
    public static let shared = SavedSongsManager()

    @Published public private(set) var songs: [SavedSong] = []

    /// Set while `songs` is empty because the stored ones can't be used.
    @Published public private(set) var problem: StoredDataProblem?
    @Published var saveError: String?
    /// Why `toggleSave` was refused.
    var refusedMessage: String? { problem?.message(for: "loved songs") }
    private var firstLoad: Task<Void, Never>?
    /// The stored songs are in memory, so saving can't lose any.
    private var isLoaded = false
    private var rereads = Set<AnyCancellable>()
    private let saver: @MainActor ([SavedSong]) async throws -> Void
    private var lastSave: Task<Void, Never>?

    init(saver: (@MainActor ([SavedSong]) async throws -> Void)? = nil) {
        self.saver = saver ?? { songs in
            try await PersistenceService.shared.save(songs, to: Constants.StorageKeys.savedSongs)
        }
        firstLoad = Task { [weak self] in await self?.loadSongs() }
        NotificationCenter.storedDataMayBeReadable
            .sink { [weak self] _ in Task { @MainActor in await self?.waitUntilLoaded() } }
            .store(in: &rereads)
        NotificationCenter.default.publisher(for: .didDeleteAllData)
            .sink { [weak self] _ in Task { @MainActor in self?.show([]) } }
            .store(in: &rereads)
    }

    /// Also reads again what could not be read before.
    func waitUntilLoaded() async {
        await firstLoad?.value
        if problem != nil { await loadSongs() }
    }

    public func isSaved(trackID: String) -> Bool {
        songs.contains { $0.trackID == trackID }
    }

    /// Toggles save state. Returns `true` if the song is now saved. Does nothing, see
    /// `refusedMessage`, while the stored songs can't be read.
    @discardableResult
    public func toggleSave(track: SXMTrack, channel: Channel?) -> Bool {
        guard isLoaded else {
            Task { await waitUntilLoaded() } // so the next try can work
            return false
        }
        if let index = songs.firstIndex(where: { $0.trackID == track.id }) {
            songs.remove(at: index)
            persist()
            return false
        } else {
            let saved = SavedSong(track: track, channel: channel)
            songs.insert(saved, at: 0)
            persist()
            return true
        }
    }

    public func removeSongs(at offsets: IndexSet) {
        songs.remove(atOffsets: offsets)
        persist()
    }

    public func moveSong(from source: IndexSet, to destination: Int) {
        songs.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    private func loadSongs() async {
        do {
            let stored: [SavedSong]? = try await PersistenceService.shared.stored(in: Constants.StorageKeys.savedSongs)
            // Another read was faster: what it loaded may have been changed since.
            if !isLoaded { show(stored ?? []) }
        } catch {
            if !isLoaded { problem = StoredDataProblem(error) }
        }
    }

    private func show(_ stored: [SavedSong]) {
        isLoaded = true
        problem = nil
        songs = stored
    }

    func waitUntilPersisted() async { await lastSave?.value }

    private func persist() {
        guard isLoaded else { return }
        lastSave = Task { [songs, lastSave] in
            await lastSave?.value
            do {
                try await saver(songs)
            } catch {
                saveError = "Failed to save loved songs: \(error.localizedDescription)"
            }
        }
    }
}
