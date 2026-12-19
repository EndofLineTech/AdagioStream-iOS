import Foundation

/// Channel search for the CarPlay search screen (beads_mobilemusic-4ie2).
/// Foundation only, so the filter and the order of answers are testable without a car.
@MainActor
final class CarPlayChannelSearch {
    private var current: Task<Void, Never>?

    /// Calls `completion` exactly once. A search replaced by a newer one answers with
    /// nothing, and always before the newer one, so it can't overwrite its results.
    func search(
        _ text: String, in channels: [Channel], limit: Int, completion: @escaping @MainActor ([Channel]) -> Void
    ) {
        let previous = current
        previous?.cancel()
        current = Task {
            await previous?.value
            guard !Task.isCancelled else { return completion([]) }
            let found: [Channel] = await Task.detached(priority: .userInitiated) {
                Self.results(for: text, in: channels, limit: limit)
            }.value
            completion(Task.isCancelled ? [] : found)
        }
    }

    /// Channels with `text` anywhere in the name, in any case. Pass `visibleChannels`:
    /// it already has the custom playlist entries and leaves out hidden groups.
    nonisolated static func results(for text: String, in channels: [Channel], limit: Int) -> [Channel] {
        let query: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return Array(channels.lazy.filter { $0.name.localizedCaseInsensitiveContains(query) }.prefix(limit))
    }

    /// What next and previous move through: the channel's own group, not the results.
    /// A custom entry stays in its playlist, even when an account has a group of that name.
    nonisolated static func ownGroup(of channel: Channel, in channels: [Channel]) -> [Channel] {
        channels.filter { other in
            guard other.group == channel.group else { return false }
            guard channel.isCustomPlaylist else { return true }
            return other.isCustomPlaylist && other.providerName == channel.providerName
        }
    }
}
