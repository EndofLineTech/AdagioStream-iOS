import Foundation

/// Channel search for the CarPlay search screen (beads_mobilemusic-4ie2).
/// Foundation only, so the filter and the order of answers are testable without a car.
@MainActor
final class CarPlayChannelSearch {
    /// Rows a driver sees first. Only these get a logo, so a keystroke never loads hundreds.
    private nonisolated static let logoRows = 12
    /// How long one answer waits for logos that are not cached.
    private let logoWait: Duration

    private var current: Task<Void, Never>?
    private var logoLoads: [Task<Void, Never>] = []

    init(logoWait: Duration = .milliseconds(300)) {
        self.logoWait = logoWait
    }

    /// Calls `completion` exactly once. A search replaced by a newer one answers with
    /// nothing, and always before the newer one, so it can't overwrite its results.
    ///
    /// CarPlay doesn't refresh a search row, so the logos come with the answer. One that
    /// misses `logoWait` keeps loading into the cache until the next search cancels it.
    func search<Logo: Sendable>(
        _ text: String, in channels: [Channel], limit: Int,
        loadLogo: @escaping @Sendable (URL) async -> Logo?,
        completion: @escaping @MainActor ([Channel], [URL: Logo]) -> Void
    ) {
        let previous = current
        previous?.cancel()
        logoLoads.forEach { $0.cancel() }
        logoLoads = []
        current = Task {
            await previous?.value
            guard !Task.isCancelled else { return completion([], [:]) }
            let found: [Channel] = await Task.detached(priority: .userInitiated) {
                Self.results(for: text, in: channels, limit: limit)
            }.value
            guard !Task.isCancelled else { return completion([], [:]) }
            let urls = Set(found.prefix(Self.logoRows).compactMap(\.logoURL))
            let logos: [URL: Logo] = await self.logos(at: urls, loadLogo: loadLogo)
            guard !Task.isCancelled else { return completion([], [:]) }
            completion(found, logos)
        }
    }

    /// The logos loaded within `logoWait`. Returns at once when the search is cancelled.
    private func logos<Logo: Sendable>(
        at urls: Set<URL>, loadLogo: @escaping @Sendable (URL) async -> Logo?
    ) async -> [URL: Logo] {
        guard !urls.isEmpty else { return [:] }
        let (stream, loaded) = AsyncStream<(URL, Logo?)>.makeStream()
        logoLoads = urls.map { url in
            Task { loaded.yield((url, await loadLogo(url))) }
        }
        let timeout = Task {
            try? await Task.sleep(for: logoWait)
            loaded.finish()
        }
        defer { timeout.cancel() }
        var logos: [URL: Logo] = [:]
        var pending: Int = urls.count
        for await (url, logo) in stream {
            logos[url] = logo
            pending -= 1
            if pending == 0 { break }
        }
        return logos
    }

    /// Channels with `text` anywhere in the name, in any case. Pass `visibleChannels`:
    /// it already has the custom playlist entries and leaves out hidden groups.
    nonisolated static func results(for text: String, in channels: [Channel], limit: Int) -> [Channel] {
        let query: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        var found: [Channel] = []
        for channel in channels {
            if found.count >= limit { break }
            if channel.name.localizedCaseInsensitiveContains(query) { found.append(channel) }
        }
        return found
    }

    /// What next and previous move through: the channel's own group, not the results.
    /// A custom entry stays in its playlist, even when an account has a group of that name.
    /// A channel that has left `channels` since the search uses the list that was searched.
    nonisolated static func ownGroup(of channel: Channel, in channels: [Channel], searched: [Channel]) -> [Channel] {
        func group(in list: [Channel]) -> [Channel] {
            list.filter { other in
                guard other.group == channel.group else { return false }
                guard channel.isCustomPlaylist else { return true }
                return other.isCustomPlaylist && other.providerName == channel.providerName
            }
        }
        let now: [Channel] = group(in: channels)
        return now.contains { $0.id == channel.id } ? now : group(in: searched)
    }
}
