import Combine
import Foundation

/// Fetches the short programme guide when an Xtream channel is tuned
/// (beads_mobilemusic-xvzl). It watches `AudioPlayerService.currentChannel`
/// from outside the player, so it also runs when only CarPlay is in use, and
/// playback never waits on it: the request runs in its own task.
@MainActor
final class ShortEPGLoader {
    static let shared = ShortEPGLoader()

    private let providerManager: ProviderManager
    private let session: URLSession?
    private var task: Task<Void, Never>?
    private var subscription: AnyCancellable?

    init(providerManager: ProviderManager? = nil, session: URLSession? = nil) {
        self.providerManager = providerManager ?? .shared
        self.session = session
    }

    func start(observing player: AudioPlayerService? = nil) {
        guard subscription == nil else { return }
        subscription = (player ?? .shared).$currentChannel
            .removeDuplicates { $0?.id == $1?.id }
            .sink { [weak self] channel in self?.channelChanged(channel) }
    }

    /// A new channel (or none) cancels the previous request, so a late result
    /// for a channel the user left is never applied.
    func channelChanged(_ channel: Channel?) {
        task?.cancel()
        task = nil
        guard let channel else { return }
        task = Task { [weak self] in await self?.load(channel) }
    }

    func waitForPendingLoad() async { await task?.value }

    /// Uses only the account that owns the channel, matched by account ID.
    /// Failures are silent: existing guide data stays and nothing is shown.
    func load(_ channel: Channel) async {
        guard !channel.isCustomPlaylist, let accountID = channel.providerID,
              let streamID = Int(channel.id),
              let account = providerManager.providers.first(where: { $0.id == accountID && $0.isEnabled }),
              case .xtreamCodes(let host, let username, let password) = account.type
        else { return }
        let api = XtreamCodesAPI(host: host, username: username, password: password, session: session)
        do {
            let entries = try await api.getShortEPG(streamID: streamID, epgKey: channel.epgKey)
            guard !Task.isCancelled else { return }
            providerManager.setShortEPG(entries, epgKey: channel.epgKey, for: account)
        } catch is CancellationError {
        } catch {
            // Never log `error`: URL errors carry the request URL, which holds the credentials.
            if (error as? URLError)?.code != .cancelled {
                DebugLogger.shared.log("XC short guide unavailable (\(type(of: error)))", category: .providers)
            }
        }
    }
}
