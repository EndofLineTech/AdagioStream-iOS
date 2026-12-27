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
}

extension CarPlayTemplateManager {

    /// The finished downloads that have an account, labelled as Android's storage
    /// screen labels them (#173). Ownerless legacy rows are left out: no account
    /// could play their files. `accounts` nil = not read yet: no one is removed.
    nonisolated static func carDownloadRows(_ records: [AudiobookDownloadRecord], accounts: [Provider]?) -> [CarPlayDownloadRow] {
        records.compactMap { record in
            guard record.status == .completed, let accountID = record.accountID else { return nil }
            return CarPlayDownloadRow(recordID: record.id, accountID: accountID, title: record.title,
                                      detail: storageSubtitle(record.author, account: downloadAccountName(accountID, accounts: accounts)))
        }
    }

    /// Whose copy a download is, for CarPlay and the Storage screen (Android #173, beads_mobilemusic-5md7):
    /// its account's `downloadAccountLabel`; "Removed account" only when the accounts were read and it isn't
    /// among them; nil when ownerless or the accounts aren't read, so no live account's copy is called removed.
    nonisolated static func downloadAccountName(_ accountID: String?, accounts: [Provider]?) -> String? {
        guard let accountID, let accounts else { return nil }
        return accounts.first { $0.id.uuidString == accountID }.map(downloadAccountLabel) ?? "Removed account"
    }

    /// A download row's second line: the account first, so truncation never hides it, then the author or show.
    nonisolated static func storageSubtitle(_ author: String?, account: String?) -> String? {
        let detail = [account, author?.isEmpty == false ? author : nil].compactMap { $0 }.joined(separator: " · ")
        return detail.isEmpty ? nil : detail
    }

    /// An account's name, or "Audiobookshelf" when it is empty or could show its address or login:
    /// as Android's `exportedAccountName`, it holds `://`, `@`, the user name, or a 3+ character piece
    /// of the address (split at `/?&=#:@;`, also percent-decoded), or is shaped like a host (`example.tv`,
    /// `10.0.0.5:8000`). Also a 3+ character name inside the host: `Example` (Android bead ss6w).
    // ponytail: a name that merely shares a 3+ letter word with the address gets the default too; safe side, as Android.
    nonisolated static func downloadAccountLabel(_ provider: Provider) -> String {
        let name = provider.name.trimmingCharacters(in: .whitespaces)
        var tokens: [String] = []
        var hostName = ""
        if case .audiobookshelf(let host, let username, let password) = provider.type {
            hostName = host.host ?? ""
            tokens = host.absoluteString.split(whereSeparator: { "/?&=#:@;".contains($0) }).map(String.init).filter { $0.count >= 3 }
            tokens += tokens.compactMap { $0.removingPercentEncoding }
            tokens += [username, password].filter { !$0.isEmpty }   // its password too, as exportedAccountName
        }
        let holdsLogin = (["://", "@"] + tokens).contains { name.localizedCaseInsensitiveContains($0) }
        let partOfHost = name.count >= 3 && hostName.localizedCaseInsensitiveContains(name)
        let hostShaped = name.range(of: #"^[a-z0-9-]+(\.[a-z0-9-]+)+(:\d+)?$"#, options: [.regularExpression, .caseInsensitive]) != nil
        return name.isEmpty || holdsLogin || partOfHost || hostShaped ? "Audiobookshelf" : name
    }

    /// Root shows Downloads only when something is listed, as Podcasts needs a library.
    nonisolated static func rootShowsDownloads(_ rows: [CarPlayDownloadRow]) -> Bool { !rows.isEmpty }

    /// A tap with no account (removed, or not read yet) says so, never nothing (Android's
    /// `tellCarAccountGone`). With one, the play funnel decides, its offline copy included.
    nonisolated static func downloadTapRefusal(hasAccount: Bool) -> String? {
        hasAccount ? nil : "This account was removed."
    }

    /// Rows, refreshed only when what they show changes.
    nonisolated static func carDownloadRowsPipeline(
        _ records: some Publisher<[AudiobookDownloadRecord], Never>, accounts: some Publisher<[Provider]?, Never>
    ) -> AnyPublisher<[CarPlayDownloadRow], Never> {
        records.combineLatest(accounts).map(carDownloadRows).removeDuplicates().eraseToAnyPublisher()
    }

    /// Root "Downloads" entry; only built while `carDownloadRows` is non-empty.
    func makeDownloadsCategoryItem() -> CPListItem {
        let item = CPListItem(text: "Downloads", detailText: nil)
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
        return CPListSection(items: items)
    }

    private func playDownload(_ row: CarPlayDownloadRow) {
        let api = providerManager.audiobookshelfAPI(accountID: row.accountID)
        if let refusal = Self.downloadTapRefusal(hasAccount: api != nil) {
            presentPlaybackErrorAlert(refusal)
            return
        }
        // Gone since the list was built: the list refreshes without it. Files missing: the funnel
        // streams it, or offline says "This audiobook/episode isn't downloaded…", as Android.
        guard let api, let record = DownloadManager.shared.downloadRecord(id: row.recordID, accountID: row.accountID) else { return }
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
