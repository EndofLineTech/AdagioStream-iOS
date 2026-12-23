import Combine
import Foundation

@MainActor
public final class CustomPlaylistManager: ObservableObject {
    public static let shared = CustomPlaylistManager()
    typealias PlaylistLoader = @MainActor () async throws -> [CustomPlaylist]
    typealias PlaylistSaver = @MainActor ([CustomPlaylist]) async throws -> Void

    @Published public private(set) var playlists: [CustomPlaylist] = []
    /// Set while `playlists` is empty because the stored ones can't be used.
    @Published public private(set) var problem: StoredDataProblem?
    @Published var saveError: String?
    /// Why `createPlaylist` was refused.
    var refusedMessage: String? { problem?.message(for: "playlists") }

    private let playlistLoader: PlaylistLoader
    private let playlistSaver: PlaylistSaver
    private var hydrationTask: Task<Void, Never>?
    /// The stored playlists are in memory, so saving can't lose any.
    private var isLoaded = false
    private var rereads = Set<AnyCancellable>()
    private var persistenceTask: Task<Void, Never>?

    init(playlistLoader: PlaylistLoader? = nil, playlistSaver: PlaylistSaver? = nil) {
        self.playlistLoader = playlistLoader ?? {
            try await PersistenceService.shared.stored(in: Constants.StorageKeys.customPlaylists) ?? []
        }
        self.playlistSaver = playlistSaver ?? { playlists in
            try await PersistenceService.shared.save(playlists, to: Constants.StorageKeys.customPlaylists)
        }
        hydrationTask = Task { @MainActor [weak self] in
            await self?.loadPlaylists()
        }
        NotificationCenter.storedDataMayBeReadable
            .sink { [weak self] _ in Task { @MainActor in await self?.waitUntilHydrated() } }
            .store(in: &rereads)
        NotificationCenter.default.publisher(for: .didDeleteAllData)
            .sink { [weak self] _ in Task { @MainActor in self?.show([]) } }
            .store(in: &rereads)
    }

    // MARK: - Playlist CRUD

    /// Nil, see `refusedMessage`, while the stored playlists can't be read. All other changes
    /// need a playlist from the list, which is empty then.
    public func createPlaylist(name: String) -> CustomPlaylist? {
        guard isLoaded else {
            Task { await waitUntilHydrated() } // so the next try can work
            return nil
        }
        let playlist = CustomPlaylist(name: name)
        playlists.append(playlist)
        persist()
        return playlist
    }

    public func renamePlaylist(_ playlistID: UUID, to name: String) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        playlists[index].name = name
        playlists[index].updatedAt = Date()
        persist()
    }

    public func deletePlaylist(_ playlistID: UUID) {
        playlists.removeAll { $0.id == playlistID }
        persist()
    }

    public func movePlaylists(from source: IndexSet, to destination: Int) {
        playlists.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    // MARK: - Group CRUD

    public func addGroup(named name: String, to playlistID: UUID) -> CustomPlaylistGroup? {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return nil }
        let group = CustomPlaylistGroup(name: name)
        playlists[index].groups.append(group)
        playlists[index].updatedAt = Date()
        persist()
        return group
    }

    public func renameGroup(_ groupID: UUID, to name: String, in playlistID: UUID) {
        guard let pi = playlists.firstIndex(where: { $0.id == playlistID }),
              let gi = playlists[pi].groups.firstIndex(where: { $0.id == groupID }) else { return }
        playlists[pi].groups[gi].name = name
        playlists[pi].updatedAt = Date()
        persist()
    }

    public func deleteGroup(_ groupID: UUID, from playlistID: UUID) {
        guard let pi = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        playlists[pi].groups.removeAll { $0.id == groupID }
        playlists[pi].updatedAt = Date()
        persist()
    }

    public func moveGroups(from source: IndexSet, to destination: Int, in playlistID: UUID) {
        guard let pi = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        playlists[pi].groups.move(fromOffsets: source, toOffset: destination)
        playlists[pi].updatedAt = Date()
        persist()
    }

    // MARK: - Entry CRUD

    public func addEntry(_ entry: CustomPlaylistEntry, to groupID: UUID, in playlistID: UUID) {
        guard let pi = playlists.firstIndex(where: { $0.id == playlistID }),
              let gi = playlists[pi].groups.firstIndex(where: { $0.id == groupID }) else { return }
        playlists[pi].groups[gi].entries.append(entry)
        playlists[pi].updatedAt = Date()
        persist()
    }

    public func removeEntry(_ entryID: UUID, from groupID: UUID, in playlistID: UUID) {
        guard let pi = playlists.firstIndex(where: { $0.id == playlistID }),
              let gi = playlists[pi].groups.firstIndex(where: { $0.id == groupID }) else { return }
        playlists[pi].groups[gi].entries.removeAll { $0.id == entryID }
        playlists[pi].updatedAt = Date()
        persist()
    }

    public func moveEntries(from source: IndexSet, to destination: Int, in groupID: UUID, in playlistID: UUID) {
        guard let pi = playlists.firstIndex(where: { $0.id == playlistID }),
              let gi = playlists[pi].groups.firstIndex(where: { $0.id == groupID }) else { return }
        playlists[pi].groups[gi].entries.move(fromOffsets: source, toOffset: destination)
        playlists[pi].updatedAt = Date()
        persist()
    }

    // MARK: - Convenience

    public func addChannel(_ channel: Channel, to groupID: UUID, in playlistID: UUID) {
        let entry = CustomPlaylistEntry(channel: channel)
        addEntry(entry, to: groupID, in: playlistID)
    }

    // MARK: - Persistence

    private func loadPlaylists() async {
        do {
            let stored = try await playlistLoader()
            // Another read was faster: what it loaded may have been changed since.
            guard !isLoaded else { return }
            let renamed = Self.withoutLoginNames(stored)
            show(renamed)
            if renamed != stored { persist() }
        } catch {
            if !isLoaded { problem = StoredDataProblem(error) }
        }
    }

    /// Builds before lv2d could name a shared stream with its whole address, login included (j43s). Such a
    /// name gets the one a share gets now (`ProviderFormValidation.sharedEntryName`); only the name changes,
    /// and a second run changes nothing. A blank name holds no login and is left alone.
    static func withoutLoginNames(_ playlists: [CustomPlaylist]) -> [CustomPlaylist] {
        var playlists = playlists
        for pi in playlists.indices {
            for gi in playlists[pi].groups.indices {
                for ei in playlists[pi].groups[gi].entries.indices {
                    let entry = playlists[pi].groups[gi].entries[ei]
                    guard !entry.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          ShareURLValidation.usableName(entry.name, url: entry.streamURL) == nil else { continue }
                    playlists[pi].groups[gi].entries[ei].name =
                        ProviderFormValidation.sharedEntryName(typed: nil, url: entry.streamURL)
                }
            }
        }
        return playlists
    }

    private func show(_ stored: [CustomPlaylist]) {
        isLoaded = true
        problem = nil
        playlists = stored
    }

    /// Also reads again what could not be read before.
    func waitUntilHydrated() async {
        await hydrationTask?.value
        if problem != nil { await loadPlaylists() }
    }

    func waitUntilPersisted() async {
        await persistenceTask?.value
    }

    private func persist() {
        guard isLoaded else { return }
        let playlists = playlists
        let precedingTask = persistenceTask
        persistenceTask = Task { @MainActor [weak self, playlistSaver] in
            await precedingTask?.value
            do {
                try await playlistSaver(playlists)
            } catch {
                self?.saveError = "Failed to save playlists: \(error.localizedDescription)"
            }
        }
    }
}
