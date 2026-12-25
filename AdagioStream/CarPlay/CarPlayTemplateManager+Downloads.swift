import CarPlay
import Combine
import Foundation
import UIKit

// beads_mobilemusic-pat9 (parity-3c0, Android #182) — CarPlay Downloads list.
//
// Built from `DownloadManager.audiobookDownloads` and the saved accounts only,
// so it works offline from a cold start. Taps go through the same
// playAudiobook / playPodcastEpisode funnels as the library, with the row's own
// account; those fall back to the downloaded file when offline.

/// One row of the car's Downloads list. Only what the row shows: a saved place
/// (written every ~20 s while playing) must not count as a change.
struct CarPlayDownloadRow: Equatable {
    let recordID: String
    let accountID: String
    let title: String
    /// "Account · Author" (an episode's author is its show); "Removed account" in place of a gone account.
    let detail: String?
    let accountRemoved: Bool
}

extension CarPlayTemplateManager {

    /// The finished downloads that have an account, labelled as Android's storage
    /// screen labels them (#173). Ownerless legacy rows are left out: no account
    /// could play their files. `accounts` nil = not read yet: no one is removed.
    nonisolated static func carDownloadRows(_ records: [AudiobookDownloadRecord], accounts: [Provider]?) -> [CarPlayDownloadRow] {
        records.compactMap { record in
            guard record.status == .completed, let accountID = record.accountID else { return nil }
            let removed = accounts != nil && accounts?.contains { $0.id.uuidString == accountID } == false
            let account = removed ? "Removed account" : accounts?.first { $0.id.uuidString == accountID }.map(downloadAccountLabel)
            let author = record.author?.isEmpty == false ? record.author : nil
            let detail = [account, author].compactMap { $0 }.joined(separator: " · ")
            return CarPlayDownloadRow(recordID: record.id, accountID: accountID, title: record.title,
                                      detail: detail.isEmpty ? nil : detail, accountRemoved: removed)
        }
    }

    /// An account's name, or "Audiobookshelf" when the name holds its address or login,
    /// so no login shows on the car screen (Android's `exportedAccountName`).
    // ponytail: substring checks only; Android also catches bare host-shaped names. Share with 5md7's storage labels.
    nonisolated static func downloadAccountLabel(_ provider: Provider) -> String {
        let name = provider.name.trimmingCharacters(in: .whitespaces)
        var pieces = ["://", "@"]
        if case .audiobookshelf(let host, let username, _) = provider.type {
            pieces += [host.host, username].compactMap { $0 }.filter { !$0.isEmpty }
        }
        let holdsLogin = pieces.contains { name.localizedCaseInsensitiveContains($0) }
        return name.isEmpty || holdsLogin ? "Audiobookshelf" : name
    }

    /// Rows, refreshed only when what they show changes.
    nonisolated static func carDownloadRowsPipeline(
        _ records: some Publisher<[AudiobookDownloadRecord], Never>, accounts: some Publisher<[Provider]?, Never>
    ) -> AnyPublisher<[CarPlayDownloadRow], Never> {
        records.combineLatest(accounts).map(carDownloadRows).removeDuplicates().eraseToAnyPublisher()
    }

    /// Root "Downloads" entry; only built while `carDownloadRows` is non-empty.
    func makeDownloadsCategoryItem() -> CPListItem {
        let item = CPListItem(text: "Downloads", detailText: "Play offline")
        item.accessoryType = .disclosureIndicator
        item.setImage(downloadSymbol("arrow.down.circle"))
        item.handler = { [weak self] _, completion in
            guard let self else { completion(); return }
            let template = CPListTemplate(title: "Downloads", sections: [self.downloadSection()])
            self.downloadsTemplate = template
            self.interfaceController.pushTemplate(template, animated: true, completion: nil)
            completion()
        }
        return item
    }

    func downloadSection() -> CPListSection {
        let items = carDownloadRows.map { row in
            let item = CPListItem(text: row.title, detailText: row.detail)
            let isEpisode = AudiobookDownloadRecord.parseEpisodeRecordID(row.recordID) != nil
            let cover = DownloadManager.coverFileURL(recordID: row.recordID, accountID: row.accountID)
                .flatMap { UIImage(contentsOfFile: $0.path) }
            item.setImage(cover.map(scaledDownloadCover) ?? downloadSymbol(isEpisode ? "mic" : "book.closed"))
            item.handler = { [weak self] _, completion in
                self?.playDownload(row)
                completion()
            }
            return item
        }
        return CPListSection(items: items.isEmpty ? [Self.emptyMusicItem("No downloads")] : items)
    }

    private func playDownload(_ row: CarPlayDownloadRow) {
        if row.accountRemoved {
            presentPlaybackErrorAlert("This account was removed.", short: "Account removed")
            return
        }
        guard let api = providerManager.audiobookshelfAPI(accountID: row.accountID),
              let record = DownloadManager.shared.downloadedBook(itemID: row.recordID, accountID: row.accountID) else { return }
        log.log("Downloads: play \"\(record.title)\"", category: .carplay)
        if let (episode, context) = record.reconstructedEpisode() {
            audioPlayer.playPodcastEpisode(episode, via: api, context: context)
        } else {
            audioPlayer.playAudiobook(record.reconstructedBook(), via: api)
        }
        pushNowPlaying()
    }

    private func scaledDownloadCover(_ image: UIImage) -> UIImage {
        let size = CGSize(width: 40, height: 40)
        return UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    private func downloadSymbol(_ name: String) -> UIImage {
        let config = UIImage.SymbolConfiguration(pointSize: 32, weight: .medium)
        return scaledDownloadCover(UIImage(systemName: name, withConfiguration: config) ?? UIImage())
    }
}
