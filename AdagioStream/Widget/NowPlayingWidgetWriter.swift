import Combine
import Foundation
import WidgetKit
#if canImport(UIKit)
import UIKit
#endif

/// Keeps the widget's snapshot in the App Group equal to what the player does.
/// Watches the player from outside, like `ShortEPGLoader`.
@MainActor
final class NowPlayingWidgetWriter {
    /// Loads a small image. Stable images (logos, book covers) are cached on disk.
    typealias ArtworkLoader = (_ url: URL, _ isStable: Bool) async -> Data?

    static let shared = NowPlayingWidgetWriter(url: storageURL, loadArtwork: thumbnail) {
        WidgetCenter.shared.reloadTimelines(ofKind: NowPlayingSnapshot.widgetKind)
    }

    private static var storageURL: URL? {
        StorageLocation.isTestRun
            ? FileManager.default.temporaryDirectory.appendingPathComponent("now-playing-widget-test.plist")
            : NowPlayingSnapshot.appGroupURL
    }

    private let player = AudioPlayerService.shared
    private let url: URL?
    private let loadArtwork: ArtworkLoader
    private let reload: () -> Void
    private var subscription: AnyCancellable?
    /// What the widget has, nil when that isn't known.
    private var written: NowPlayingSnapshot? = .notPlaying

    /// Only kept in memory: an image address can hold a login.
    private struct ArtworkSource: Equatable {
        let itemID: String
        let url: URL
        let isStable: Bool
    }
    private var artworkSource: ArtworkSource?
    private var artwork: Data?
    private var artworkFailed = false

    init(url: URL?, loadArtwork: @escaping ArtworkLoader, reload: @escaping () -> Void) {
        self.url = url
        self.loadArtwork = loadArtwork
        self.reload = reload
    }

    /// Called at launch. Writes the true state first: a force-quit while playing
    /// leaves `Playing` behind.
    func start() {
        guard subscription == nil, let url else { return }
        written = FileManager.default.fileExists(atPath: url.path) ? NowPlayingSnapshot.load(from: url) : .notPlaying
        update()
        // The player publishes many times a second while a station opens.
        subscription = player.objectWillChange
            .throttle(for: .milliseconds(250), scheduler: DispatchQueue.main, latest: true)
            .receive(on: DispatchQueue.main)  // after the change
            .sink { [weak self] _ in self?.update() }
    }

    /// Writes the player's state if the widget would show something else.
    func update() {
        guard let url else { return }
        let source = currentArtworkSource
        if source != artworkSource {
            artworkSource = source
            artwork = nil
            fetchArtwork()
        }
        let snapshot = NowPlayingSnapshot.make(
            title: currentTitle, isPlaying: player.isPlaying, isBuffering: player.isBuffering,
            error: player.error, artwork: artwork
        )
        guard snapshot != written else { return }
        do {
            try snapshot.save(to: url)
        } catch {
            return  // before the first unlock; the next change tries again
        }
        if artworkFailed { fetchArtwork() }
        written = snapshot
        reload()
    }

    /// Delete All My Data. Call it with the player stopped, or the next change
    /// writes a new snapshot.
    func clear() {
        guard let url else { return }
        artworkSource = nil
        artwork = nil
        artworkFailed = false
        try? FileManager.default.removeItem(at: url)
        written = .notPlaying
        reload()
    }

    // MARK: Player state

    /// The mini player's first line.
    private var currentTitle: String? {
        if let book = player.currentAudiobook { return player.currentChapter?.title ?? book.title }
        return player.nowPlaying?.displayTitle
    }

    /// The station's logo or the item's cover. Not the cover of a song on the
    /// radio, as the widget names the station.
    private var currentArtworkSource: ArtworkSource? {
        if let book = player.currentAudiobook {
            return player.nowPlayingArtworkURL.map { ArtworkSource(itemID: "book:\(book.id)", url: $0, isStable: true) }
        }
        switch player.playbackSource {
        case .radio(let channel):
            return channel.logoURL.map { ArtworkSource(itemID: "radio:\(channel.id)", url: $0, isStable: true) }
        case .library(let queue, let index):
            return player.nowPlayingArtworkURL.map { ArtworkSource(itemID: "track:\(queue[index].id)", url: $0, isStable: false) }
        case .audiobook, nil:
            return nil
        }
    }

    private func fetchArtwork() {
        artworkFailed = false
        guard let source = artworkSource else { return }
        Task { [weak self, loadArtwork] in
            let data = await loadArtwork(source.url, source.isStable)
            guard let self, self.artworkSource == source else { return }
            self.artwork = data
            self.artworkFailed = data == nil
            self.update()
        }
    }

    private static func thumbnail(for url: URL, isStable: Bool) async -> Data? {
        #if canImport(UIKit)
        let cache = ImageCacheService.shared
        guard let image = isStable ? await cache.image(for: url) : await cache.ephemeralImage(for: url) else { return nil }
        return thumbnail(of: image)
        #else
        return nil
        #endif
    }

    #if canImport(UIKit)
    /// Drawn anew, so nothing but the picture is kept of the original file.
    static func thumbnail(of image: UIImage, side: CGFloat = 216) -> Data? {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let scale = min(1, side / longest)
        let size = CGSize(width: max(1, image.size.width * scale), height: max(1, image.size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }
    #endif
}
