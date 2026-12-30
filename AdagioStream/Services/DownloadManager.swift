import Foundation
import Combine
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif

// MARK: - DownloadProgress

/// Live progress snapshot for a single in-flight download.
public struct DownloadProgress: Sendable {
    /// Bytes received so far.
    public let bytesReceived: Int64
    /// Expected total bytes (nil when the server did not send Content-Length).
    public let totalBytes: Int64?

    /// A fractional progress value in [0, 1], or `nil` when total is unknown.
    public var fraction: Double? {
        guard let total = totalBytes, total > 0 else { return nil }
        return min(1.0, Double(bytesReceived) / Double(total))
    }
}

// MARK: - DownloadManager

/// Downloads original track files from a Navidrome server, stores them on
/// disk under `<Application Support>/Adagio Stream/Downloads/`, and tracks
/// lifecycle state in the GRDB `downloads` table.
///
/// **Concurrency model** — `@MainActor` `ObservableObject` so SwiftUI views
/// can observe `@Published` properties directly.  The background URLSession
/// delegate callbacks arrive on `delegateQueue` (a serial background queue)
/// and hop onto the main actor via `Task { @MainActor in … }` for all state
/// mutations.
///
/// **Background URLSession** — uses
/// `URLSessionConfiguration.background(withIdentifier:)` so in-flight
/// downloads continue when the app is backgrounded or suspended by iOS.
/// The session identifier is `com.adagiostream.downloads`.
///
/// **Task ↔ trackId mapping** — each `URLSessionDownloadTask` has its
/// `taskDescription` set to the Navidrome track ID.  This survives across
/// app restarts: on relaunch `reconcileBackgroundSession()` iterates the
/// session's existing tasks and reconciles them with the GRDB row for each
/// `taskDescription`.
///
/// **Concurrency cap** — the background session handles its own scheduling.
/// We still gate `download()` with an in-memory `enqueued` set so we do not
/// accidentally create duplicate tasks if `download()` is called twice before
/// a relaunch reconciliation completes.
///
/// **Byte-range resume** — when a task fails or is cancelled, `resumeData`
/// (an opaque blob) is persisted to
/// `<AppSupport>/Adagio Stream/ResumeData/<trackId>.resumedata`.  On the
/// next call to `download()` the data is read back and the task is created
/// via `downloadTask(withResumeData:)`.  If the resume data is stale or
/// unavailable, a fresh download is started from byte 0.
///
/// **Launch reconciliation** — on init the manager queries the background
/// session's running tasks.  Tasks that are still running are left alone
/// (their GRDB row stays `.downloading`).  Rows stuck in `.downloading`
/// with NO corresponding live task are marked `.failed` so the UI shows a
/// retry prompt.
///
/// **tvOS** — `URLSession(configuration: .background(…))` exists on tvOS;
/// the `handleEventsForBackgroundURLSession` app-delegate callback is
/// iOS-only and is guarded with `#if os(iOS)`.
@MainActor
public final class DownloadManager: NSObject, ObservableObject {

    // MARK: - Background session identifier

    public static let backgroundSessionIdentifier = "com.adagiostream.downloads"

    // MARK: - Singleton

    public static let shared = DownloadManager()

    // MARK: - Max concurrent downloads

    /// The background URLSession manages its own scheduling.  This constant
    /// is kept for API compatibility and informational purposes.
    public let maxConcurrentDownloads = 3

    // MARK: - Observable state

    /// Live progress for in-flight downloads, keyed by track ID.
    @Published public private(set) var progress: [String: DownloadProgress] = [:]

    /// Snapshot of all known download records.  Refreshed after every state change.
    @Published public private(set) var downloads: [DownloadRecord] = []

    /// Snapshot of all audiobook download records (E3 / mkj.1). Separate from
    /// `downloads` (music tracks) so the two offline lists never mix.
    @Published public private(set) var audiobookDownloads: [AudiobookDownloadRecord] = []

    // MARK: - Private state

    private let store: NavidromeStore
    /// The last write of a downloaded book's place, see `updateDownloadedCurrentTime`.
    private var currentTimeWrite: Task<Void, Never>?
    private var isStoreRead = false
    private var reread: AnyCancellable?
    private let downloadsDirectory: URL

    /// The background URLSession.  `self` is the delegate.
    private lazy var backgroundSession: URLSession = {
        let config = URLSessionConfiguration.background(
            withIdentifier: Self.backgroundSessionIdentifier
        )
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// Tracks IDs of tasks we have enqueued in the current process so we can
    /// avoid creating duplicate tasks if download() is called twice quickly.
    private var enqueuedTrackIDs: Set<String> = []

    /// The ABS API per in-flight copy, so a background file task that 401s can
    /// re-fetch a fresh token and re-enqueue itself (ymf.5). Keyed by `downloadKey`.
    private var bookAPIs: [String: AudiobookshelfAPI] = [:]

    /// Book file task descriptions we've already re-authed once, so a persistent
    /// 401 fails the book instead of looping (ymf.5 — one re-auth per file).
    private var reauthedBookTasks: Set<String> = []

    // MARK: - Static path helpers (nonisolated — safe to call from delegates)

    /// Derives the resume-data directory path without accessing any
    /// actor-isolated state.  Safe to call from `nonisolated` delegate methods.
    nonisolated static func resumeDataDirectory() -> URL {
        let appSupport = StorageLocation.applicationSupport
        return appSupport
            .appendingPathComponent(Constants.appName, isDirectory: true)
            .appendingPathComponent("ResumeData", isDirectory: true)
    }

    /// Returns the on-disk URL for resume data keyed by track ID.
    /// Safe to call from `nonisolated` contexts.
    nonisolated static func resumeDataURL(forTrackID trackID: String) -> URL {
        // Same mapping as the download file name; empty IDs (refused upstream) get an inert name.
        let name = safeFileName(trackID) ?? "_invalid_"
        return resumeDataDirectory().appendingPathComponent("\(name).resumedata")
    }

    // MARK: - Path safety (gnm.2)
    // Every server-supplied ID/suffix that becomes a path component goes through
    // these helpers. Never build a path under `downloadsDirectory()` any other way.

    private nonisolated static let safePathChars = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-#"
    )

    /// `s` if it is a single safe path component, else nil. Allowlist is
    /// `[A-Za-z0-9._-]` plus `#` (ABS episode record ids are `ep#<show>#<ep>`).
    nonisolated static func safePathComponent(_ s: String) -> String? {
        guard !s.isEmpty, s != ".", s != "..",
              s.unicodeScalars.allSatisfy({ safePathChars.contains($0) }) else { return nil }
        return s
    }

    /// File-name stem for a server-supplied ID: the ID itself when it passes the
    /// allowlist (legacy paths stay byte-identical), otherwise `x-` + SHA256 hex of its
    /// UTF-8 bytes (deterministic, 66 safe chars, can't traverse). Nil only for "".
    /// Opaque Subsonic IDs like `tr:1` or `a+b=c` therefore still download.
    /// ponytail: an allowlisted ID that is literally `x-<64 hex>` could alias a hashed
    /// one; only reachable by choosing a SHA256 preimage, and it stays inside Downloads.
    nonisolated static func safeFileName(_ s: String) -> String? {
        if let ok = safePathComponent(s) { return ok }
        guard !s.isEmpty else { return nil }
        return "x-" + SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Resolves a DB-stored `localPath` to a file URL inside the CURRENT Downloads dir,
    /// or nil if it can't be proven to be inside. gnm.5: new rows store a path relative
    /// to Downloads (survives a container-UUID change on restore/reinstall); legacy rows
    /// hold an absolute path, which is rebased onto the current Downloads dir when it
    /// contains a `/Downloads/` segment (the last one). Every stored-path reader/writer goes through here;
    /// the containment check runs on the final, standardized result so `../` can't escape.
    nonisolated static func resolveStoredPath(_ stored: String) -> URL? {
        guard !stored.isEmpty else { return nil }
        var relative = stored
        if stored.hasPrefix("/") {
            if isInsideDownloads(URL(fileURLWithPath: stored)) { return URL(fileURLWithPath: stored).standardizedFileURL }
            guard let r = stored.range(of: "/Downloads/", options: .backwards) else { return nil }
            relative = String(stored[r.upperBound...])
        }
        let url = downloadsDirectory().appendingPathComponent(relative).standardizedFileURL
        return isInsideDownloads(url) ? url : nil
    }

    /// The form persisted in `localPath`: `url` relative to Downloads, or nil if outside it.
    nonisolated static func storedPath(for url: URL) -> String? {
        guard isInsideDownloads(url) else { return nil }
        let root = downloadsDirectory().standardizedFileURL.path
        return String(url.standardizedFileURL.path.dropFirst(root.count + 1))
    }

    /// Size in bytes of a stored file, only if it resolves inside Downloads.
    nonisolated static func storedFileSize(atPath stored: String) -> Int64? {
        guard let url = resolveStoredPath(stored),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
        else { return nil }
        return size
    }

    /// Removes a DB-stored file path only when it resolves inside Downloads. Rows written
    /// by pre-231 builds may hold hostile paths; every stored-path removal goes here.
    @discardableResult
    nonisolated static func removeStoredFile(atPath path: String) -> Bool {
        guard let url = resolveStoredPath(path) else { return false }
        // A stored path names a file; a hostile row like "abs" must not wipe a directory.
        // Book directories are removed via bookDirectoryURL, not here.
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue { return false }
        try? FileManager.default.removeItem(at: url)
        return true
    }

    /// True when `url` standardizes to a strict descendant of the downloads directory.
    nonisolated static func isInsideDownloads(_ url: URL) -> Bool {
        let root = downloadsDirectory().standardizedFileURL.path
        return url.standardizedFileURL.path.hasPrefix(root + "/")
    }

    /// `Downloads/<name>.<suffix>`; a bad suffix falls back to "audio". Nil for an empty ID.
    nonisolated static func trackFileURL(trackID: String, suffix: String?) -> URL? {
        guard let id = safeFileName(trackID) else { return nil }
        let ext = suffix.flatMap(safePathComponent) ?? "audio"
        let url = downloadsDirectory().appendingPathComponent("\(id).\(ext)")
        return isInsideDownloads(url) ? url : nil
    }

    /// One account's folder for a book or episode,
    /// `Downloads/abs-accounts/<accountID>/<bookID>/`, so two accounts' copies
    /// never share a file (beads_mobilemusic-r1kr). The account is a provider
    /// UUID, never a login or address. A row with no owner (`nil`) uses
    /// `Downloads/abs/<bookID>/`, where every build before r1kr put its files;
    /// those rows keep their stored paths. Nil for an empty ID or account.
    nonisolated static func bookDirectoryURL(bookID: String, accountID: String?) -> URL? {
        guard let id = safeFileName(bookID) else { return nil }
        var url = downloadsDirectory()
        if let accountID {
            guard let account = safeFileName(accountID) else { return nil }
            url = url.appendingPathComponent("abs-accounts", isDirectory: true).appendingPathComponent(account, isDirectory: true)
        } else {
            url = url.appendingPathComponent("abs", isDirectory: true)
        }
        url = url.appendingPathComponent(id, isDirectory: true)
        return isInsideDownloads(url) ? url : nil
    }

    /// Derives the downloads directory path without accessing any
    /// actor-isolated state.  Safe to call from `nonisolated` delegate methods.
    nonisolated static func downloadsDirectory() -> URL {
        let appSupport = StorageLocation.applicationSupport
        return appSupport
            .appendingPathComponent(Constants.appName, isDirectory: true)
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    // MARK: - Init

    /// Production initialiser — uses the shared GRDB store.
    public convenience override init() {
        self.init(store: NavidromeStore.shared)
    }

    /// Injectable initialiser for tests.
    init(store: NavidromeStore) {
        self.store = store

        let appSupport = StorageLocation.applicationSupport
        let appDir = appSupport.appendingPathComponent(Constants.appName, isDirectory: true)
        downloadsDirectory = appDir.appendingPathComponent("Downloads", isDirectory: true)

        try? FileManager.default.createDirectory(
            at: downloadsDirectory,
            withIntermediateDirectories: true
        )
        try? FileManager.default.createDirectory(
            at: Self.resumeDataDirectory(),
            withIntermediateDirectories: true
        )

        super.init()

        readStore()
        // Started before the first unlock: read it when that is possible.
        if !isStoreRead {
            reread = NotificationCenter.storedDataMayBeReadable.sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, !self.isStoreRead else { return }
                    self.readStore()
                }
            }
        }
    }

    private func readStore() {
        guard (try? store.writer) != nil else { return }
        isStoreRead = true
        // Hydrate the observable snapshots.
        refreshDownloads()
        refreshAudiobookDownloads()

        // Reconcile the background session with the DB — running tasks are
        // left alive; stuck rows (no live task) are marked .failed.
        Task { @MainActor [weak self] in
            await self?.reconcileBackgroundSession()
        }
    }

    // MARK: - Public API

    /// Starts (or resumes) a download for the given track.
    ///
    /// - Parameters:
    ///   - track: The `Track` record to download.
    ///   - api: The `NavidromeAPI` instance to use for building the download URL.
    ///
    /// If a completed download already exists for the track ID this method is
    /// a no-op.  If a previous failed/paused row exists it is reset to queued
    /// and re-enqueued.  Byte-range resume is attempted automatically when
    /// persisted resume data exists for the track.
    public func download(track: Track, via api: NavidromeAPI) {
        let trackID = track.id

        // Store title/artist/album so the download shows real names offline.
        // A failed save must never stop the download.
        try? store.cacheForDownload(track)

        // Idempotency guard — don't re-download a completed track.
        if let existing = try? store.download(forTrackID: trackID),
           existing.status == .completed {
            return
        }

        // Don't create a duplicate task if one is already enqueued or running.
        if enqueuedTrackIDs.contains(trackID) { return }

        let now = Int(Date().timeIntervalSince1970)
        guard let localURL = Self.trackFileURL(trackID: trackID, suffix: track.suffix) else {
            // Refused (empty ID): surface a failed row instead of returning silently.
            try? store.upsert(download: DownloadRecord(
                id: trackID, status: .failed, localPath: nil, resumeOffset: 0,
                error: "Invalid track ID", createdAt: now, updatedAt: now
            ))
            refreshDownloads()
            return
        }
        let localPath = Self.storedPath(for: localURL) ?? localURL.lastPathComponent

        let record = DownloadRecord(
            id: trackID,
            status: .queued,
            localPath: localPath,
            resumeOffset: 0,
            error: nil,
            createdAt: now,
            updatedAt: now
        )

        try? store.upsert(download: record)
        refreshDownloads()

        startBackgroundTask(trackID: trackID, api: api)
    }

    /// Cancels an in-flight or queued download, capturing resumeData for
    /// later byte-range resume.  The GRDB row is left with status `.failed`.
    public func cancelDownload(trackID: String) {
        progress.removeValue(forKey: trackID)
        enqueuedTrackIDs.remove(trackID)

        // Find the live task and cancel it, requesting resume data.
        backgroundSession.getAllTasks { tasks in
            let matchingTask = tasks.first { Self.isMusicTask($0, trackID: trackID) }
            if let downloadTask = matchingTask as? URLSessionDownloadTask {
                downloadTask.cancel(byProducingResumeData: { data in
                    if let data {
                        Self.persistResumeData(data, forTrackID: trackID)
                        // Holds the Navidrome login: not kept for a download deleted meanwhile.
                        if Self.isRowGone(trackID: trackID) { Self.clearResumeData(forTrackID: trackID) }
                    }
                })
            } else {
                matchingTask?.cancel()
            }
        }

        try? store.updateDownload(
            trackID: trackID,
            status: .failed,
            error: "Cancelled"
        )
        refreshDownloads()
    }

    /// Deletes the download row and any associated on-disk file and resume data.
    public func deleteDownload(trackID: String) {
        progress.removeValue(forKey: trackID)
        enqueuedTrackIDs.remove(trackID)

        // Cancel the task if it is running.
        backgroundSession.getAllTasks { tasks in
            tasks.first(where: { Self.isMusicTask($0, trackID: trackID) })?.cancel()
        }

        // Remove the file if it exists.
        if let record = try? store.download(forTrackID: trackID),
           let path = record.localPath {
            Self.removeStoredFile(atPath: path)
        }

        // Remove persisted resume data.
        Self.clearResumeData(forTrackID: trackID)

        try? store.deleteDownload(forTrackID: trackID)
        refreshDownloads()
    }

    /// Returns the on-disk URL for a completed download, or `nil` when the
    /// track is not yet downloaded or the file is missing.
    ///
    /// l31.3 (local-first playback) uses this to obtain the local file URL
    /// before falling back to a stream URL.
    public func localFileURL(forTrackID trackID: String) -> URL? {
        guard let record = try? store.download(forTrackID: trackID),
              record.status == .completed,
              let path = record.localPath,
              let url = Self.resolveStoredPath(path),   // gnm.2/gnm.5: unsafe stored path == not downloaded
              FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        return url
    }

    /// Returns `true` when a completed, on-disk download exists for the track.
    public func isDownloaded(trackID: String) -> Bool {
        localFileURL(forTrackID: trackID) != nil
    }

    // MARK: - Storage accounting

    /// Returns the total number of bytes consumed by completed downloads.
    /// Computed from file sizes on disk — not from a stored value.
    /// Audiobook and episode copies count their files and cover, as Android's `sizeOf` (gjuk).
    /// Read off the main thread: SQLite and every file's size (gjuk).
    public func totalDownloadedBytes() async -> Int64 {
        let store = store
        return await Task.detached(priority: .utility) { Self.bytesUsed(in: store) }.value
    }

    nonisolated private static func bytesUsed(in store: NavidromeStore) -> Int64 {
        let books = ((try? store.allAudiobookDownloads()) ?? []).map(bytesUsed(by:)).reduce(0, +)
        return ((try? store.totalDownloadedBytes()) ?? 0) + books
    }

    /// Each book or episode copy's bytes on disk, by `downloadKey`, in any status: the files
    /// that have landed and the cover, as Android's `sizeOf` (nmco). Read off the main thread.
    public func audiobookDownloadSizes() async -> [String: Int64] {
        let store = store
        return await Task.detached(priority: .utility) {
            Dictionary(((try? store.allAudiobookDownloads()) ?? []).map { ($0.downloadKey, Self.bytesUsed(by: $0)) },
                       uniquingKeysWith: { a, _ in a })
        }.value
    }

    nonisolated private static func bytesUsed(by record: AudiobookDownloadRecord) -> Int64 {
        let cover = record.accountID.flatMap { coverFileURL(recordID: record.id, accountID: $0) }
            .flatMap { storedPath(for: $0) }.flatMap(storedFileSize) ?? 0
        return cover + record.files.compactMap(\.localPath).compactMap(storedFileSize).reduce(0, +)
    }

    /// Deletes all music download rows, on-disk files, and resume data blobs. False when a row or resume data is left.
    /// Book and episode downloads keep running (beads_mobilemusic-tceh, as Android's music queue).
    @discardableResult
    public func clearAllDownloads() -> Bool {
        enqueuedTrackIDs.removeAll()
        progress.removeAll()

        backgroundSession.getAllTasks { tasks in
            tasks.filter(Self.clearAllCancels).forEach { $0.cancel() }
        }

        // Rows first: resume data written after this finds its row gone and goes (the delegate), and what
        // was written before goes here.
        let rowsGone = (try? store.deleteAllDownloads()) != nil
        let resumeDataGone = Self.empty(Self.resumeDataDirectory())
        refreshDownloads()
        return rowsGone && resumeDataGone
    }

    /// Delete All My Data (beads_mobilemusic-pzaz, Android awjr): every download, music, books and
    /// episodes, of every account and the copies kept apart for none, in flight too, and what no row
    /// names: partial files, covers, resume data. The tasks are cancelled first; one already landing
    /// finds its row gone and deletes its file (the delegate methods below).
    /// False when something is left (parity-nhb, as Android: a row, or a file in the folders); every part still runs.
    func deleteAll() async -> Bool {
        for task in await backgroundSession.allTasks { task.cancel() }
        let musicGone = clearAllDownloads()
        let bookRowsGone = (try? store.deleteAllAudiobookDownloads()) != nil
        bookAPIs = [:]
        reauthedBookTasks = []
        let filesGone = Self.empty(downloadsDirectory)
        refreshAudiobookDownloads()
        return musicGone && bookRowsGone && filesGone
    }

    /// Removes what is in `directory`, keeping it: downloads are moved into it.
    /// True when nothing is left in it; no folder at all counts as nothing left.
    static func empty(_ directory: URL) -> Bool {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return true }
        for item in (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            try? files.removeItem(at: item)
        }
        return (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).isEmpty) == true
    }

    /// True only when the store says the track has no row; a store that can't be read keeps the file.
    nonisolated static func isRowGone(trackID: String) -> Bool {
        (try? NavidromeStore.shared.download(forTrackID: trackID) == nil) == true
    }

    // MARK: - Background completion handler (iOS only)

    #if os(iOS)
    /// The system-provided completion handler for the background session.
    /// Set by `AppDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`
    /// and called from `urlSessionDidFinishEvents(forBackgroundURLSession:)`.
    var backgroundCompletionHandler: (() -> Void)?
    #endif

    // MARK: - Resume data helpers (nonisolated static — callable from delegate methods)

    /// Persists resume data to disk for future byte-range resume.
    nonisolated static func persistResumeData(_ data: Data, forTrackID trackID: String) {
        let url = resumeDataURL(forTrackID: trackID)
        // Ensure the directory exists (may not on first launch after update).
        try? FileManager.default.createDirectory(
            at: resumeDataDirectory(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url)
    }

    /// Loads persisted resume data for a track without removing it.
    /// Returns nil when no resume data exists.
    nonisolated static func loadResumeData(forTrackID trackID: String) -> Data? {
        let url = resumeDataURL(forTrackID: trackID)
        return try? Data(contentsOf: url)
    }

    /// Removes any persisted resume data file for a track.
    nonisolated static func clearResumeData(forTrackID trackID: String) {
        let url = resumeDataURL(forTrackID: trackID)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Task creation

    /// Creates and resumes a background download task for `trackID`.
    /// Uses persisted resume data for byte-range continuation when available.
    private func startBackgroundTask(trackID: String, api: NavidromeAPI) {
        // Consume (load + delete) the resume data atomically.
        let resumeDataURL = Self.resumeDataURL(forTrackID: trackID)
        let resumeData = (try? Data(contentsOf: resumeDataURL))
        if resumeData != nil {
            try? FileManager.default.removeItem(at: resumeDataURL)
        }

        let task: URLSessionDownloadTask
        if let resumeData {
            task = backgroundSession.downloadTask(withResumeData: resumeData)
        } else {
            guard let url = api.downloadURL(trackID: trackID) else {
                try? store.updateDownload(
                    trackID: trackID,
                    status: .failed,
                    error: "Could not build download URL"
                )
                refreshDownloads()
                return
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = 300
            task = backgroundSession.downloadTask(with: request)
        }
        task.taskDescription = Self.musicTaskDescription(trackID: trackID)
        enqueuedTrackIDs.insert(trackID)

        try? store.updateDownload(trackID: trackID, status: .downloading)
        refreshDownloads()

        task.resume()
    }

    // MARK: - Audiobook downloads (E3 / mkj.1)
    //
    // Every row is one account's copy, keyed by (id, accountID)
    // (beads_mobilemusic-r1kr, Android aqd3). Lookups, requests, deletes and
    // auto-delete take the asking account and touch only its row and files.
    // A row with no owner (saved before owners) is no account's: only the
    // storage screen lists and deletes it (`deleteDownload(_:)`).

    /// taskDescription marker for a book file: `abs#<bookId>#<ino>#<accountID>`.
    /// Music tasks carry `musicTaskPrefix`, so the `abs#` prefix cleanly
    /// disambiguates the two in the shared URLSession delegate.
    ///
    /// Components are percent-encoded so a `#` inside them (an EPISODE record
    /// id is `ep#<show>#<episode>`) doesn't collide with the field separator.
    /// The account (a provider UUID, never a login or address) says whose copy
    /// the file is for (r1kr); tasks from older builds have no account part.
    nonisolated static func bookTaskDescription(bookID: String, accountID: String, ino: String) -> String {
        "abs#\(encodeTaskComponent(bookID))#\(encodeTaskComponent(ino))#\(encodeTaskComponent(accountID))"
    }

    /// taskDescription for a music task. The prefix guarantees `parseBookTaskDescription`
    /// never sees it, so a server-chosen trackID like `abs#li_x#1` can't take the book
    /// path. Tasks created by older builds carry the raw trackID and still match
    /// via `isMusicTask` / `trackID(fromTaskDescription:)`.
    nonisolated static let musicTaskPrefix = "adagio-music:"
    nonisolated static func musicTaskDescription(trackID: String) -> String { musicTaskPrefix + trackID }
    nonisolated static func trackID(fromTaskDescription d: String) -> String {
        d.hasPrefix(musicTaskPrefix) ? String(d.dropFirst(musicTaskPrefix.count)) : d
    }
    nonisolated static func isMusicTask(_ task: URLSessionTask, trackID: String) -> Bool {
        guard let d = task.taskDescription else { return false }
        return d == musicTaskDescription(trackID: trackID) || d == trackID
    }

    /// Whether Clear All Downloads cancels `task`: every task but a book or episode file's (tceh).
    nonisolated static func clearAllCancels(_ task: URLSessionTask) -> Bool {
        task.taskDescription.flatMap(parseBookTaskDescription) == nil
    }

    /// Parses a book-file taskDescription back into `(bookID, ino, accountID)`,
    /// or `nil` when the description is a plain music trackID. `accountID` is
    /// `nil` for a task from a build before r1kr (`abs#<bookId>#<ino>`).
    nonisolated static func parseBookTaskDescription(_ desc: String) -> (bookID: String, ino: String, accountID: String?)? {
        guard desc.hasPrefix("abs#"), !desc.hasPrefix(musicTaskPrefix) else { return nil }
        let parts = desc.dropFirst(4).split(separator: "#", omittingEmptySubsequences: false).map { decodeTaskComponent(String($0)) }
        guard parts.count == 2 || parts.count == 3 else { return nil }
        return (parts[0], parts[1], parts.count == 3 ? parts[2] : nil)
    }

    /// The row a book file task belongs to: `accountID`'s copy. A task from an
    /// older build names no account: it belongs to the only row with its id,
    /// or to none, and then its file is dropped (r1kr). Every row before r1kr
    /// had a unique id, so right after the upgrade that row is the task's.
    nonisolated static func taskRecord(bookID: String, accountID: String?, store: NavidromeStore) -> AudiobookDownloadRecord? {
        if let accountID { return try? store.audiobookDownload(forBook: bookID, accountID: accountID) }
        let rows = (try? store.audiobookDownloads(forBook: bookID)) ?? []
        return rows.count == 1 ? rows[0] : nil
    }

    /// Percent-encodes a task-description component so `#` (the field separator)
    /// survives the round-trip. Reserved-char-free ids encode to themselves.
    private static let taskComponentAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "_-.")   // typical id chars, kept literal
        return set
    }()
    nonisolated private static func encodeTaskComponent(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: taskComponentAllowed) ?? s
    }
    nonisolated private static func decodeTaskComponent(_ s: String) -> String {
        s.removingPercentEncoding ?? s
    }

    /// On-disk path for one file of `accountID`'s copy, in its
    /// `bookDirectoryURL` so a whole copy deletes as a directory.
    nonisolated static func bookFilePath(bookID: String, accountID: String?, ino: String) -> String? {
        guard let dir = bookDirectoryURL(bookID: bookID, accountID: accountID),
              let inoName = safeFileName(ino) else { return nil }
        let url = dir.appendingPathComponent("\(inoName).audio")
        return isInsideDownloads(url) ? url.path : nil
    }

    /// Starts downloading every file of a book for `api`'s account. `files` carry the global
    /// `startOffset`/`duration` from the streaming session joined with each
    /// file's `ino`; the manifest is persisted immediately so a relaunch can
    /// reconcile in-flight file tasks and offline playback can rebuild the
    /// timeline. A no-op when this account's copy is completed / in progress;
    /// another account's copy is never looked at or replaced (r1kr).
    /// `place`: the signed-in `users`' server place (`/play` currentTime), saved as theirs so the
    /// first offline play resumes there; a later own place already on the row is kept (w3qj).
    public func downloadBook(
        itemID: String,
        title: String,
        author: String?,
        coverPath: String?,
        duration: Double?,
        files: [AudiobookDownloadFile],
        chapters: [AudiobookChapter],
        place: (time: Double, users: [String])? = nil,
        via api: AudiobookshelfAPI
    ) {
        guard !files.isEmpty else { return }
        let owner = api.auth.providerID

        let existing = try? store.audiobookDownload(forBook: itemID, accountID: owner)
        if let existing, existing.status == .completed || existing.status == .downloading {
            return
        }

        // Ensure the copy's directory exists.
        guard let bookDir = Self.bookDirectoryURL(bookID: itemID, accountID: owner),
              files.allSatisfy({ Self.bookFilePath(bookID: itemID, accountID: owner, ino: $0.ino) != nil }) else {
            return
        }
        try? FileManager.default.createDirectory(at: bookDir, withIntermediateDirectories: true)

        let now = Int(Date().timeIntervalSince1970)
        var record = AudiobookDownloadRecord(
            id: itemID,
            title: title,
            author: author,
            coverPath: coverPath,
            duration: duration,
            status: .downloading,
            files: files,          // localPath nil until each file lands
            chapters: chapters,
            error: nil,
            createdAt: now,
            updatedAt: now,
            currentTime: existing?.currentTime,
            accountID: owner
        )
        record.placeUser = existing?.placeUser
        if let place {
            record.currentTime = AudioPlayerService.maxIgnoringNil(existing?.place(by: place.users), place.time)
            record.placeUser = AudiobookDownloadRecord.placeUser(for: place.users)
        }
        let saved = (try? store.upsert(audiobookDownload: record)) != nil
        // Every file is fetched again into this copy's folder. A row given an
        // owner (du1o) or owned before r1kr has its files in Downloads/abs/<id>/,
        // which nothing lists once the row is replaced: remove them once the new
        // row is saved, and that folder once empty, as `removeDownload` does.
        let replaced = saved ? existing : nil
        for path in replaced?.files.compactMap(\.localPath) ?? [] {
            DownloadManager.removeStoredFile(atPath: path)   // containment-checked
        }
        if replaced != nil, let old = Self.bookDirectoryURL(bookID: itemID, accountID: nil),
           (try? FileManager.default.contentsOfDirectory(atPath: old.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: old)
        }
        refreshAudiobookDownloads()

        // Keep the API so a 401'd file task can re-auth and re-enqueue (ymf.5).
        bookAPIs[record.downloadKey] = api

        // Fetch a live token once, then enqueue a task per file with the Bearer
        // header. Token-in-header keeps short-lived JWTs out of URLs/logs.
        Task { @MainActor in
            let token = await api.currentAccessToken()
            for file in files {
                self.enqueueBookFileTask(bookID: itemID, accountID: owner, ino: file.ino, token: token, api: api)
            }
            await self.saveCoverIfMissing(recordID: itemID, accountID: owner, api: api)
        }
    }

    /// Downloads whose cover was tried this launch (gjuk): one try each, a failure waits for the next launch.
    private var coverTried: Set<String> = []

    /// pat9: keeps the cover (an episode's: its show's) where `coverFileURL` says, for CarPlay
    /// offline, when it isn't there yet — as Android, which fetches it again whenever it is missing.
    /// Fetched with the token in the header, refreshed on a 401 (gjuk). Best effort: a failure
    /// changes nothing; the error is dropped unlogged. Written only if the row is still there after
    /// the fetch; a copy given an owner after r1kr (du1o) keeps its files in `abs/<id>/`, so its
    /// own folder is made for the cover — deleting the copy removes that folder.
    private func saveCoverIfMissing(recordID: String, accountID: String, api: AudiobookshelfAPI) async {
        guard let cover = Self.coverFileURL(recordID: recordID, accountID: accountID),
              !FileManager.default.fileExists(atPath: cover.path),
              let data = try? await api.coverData(itemID: AudiobookDownloadRecord.serverItemID(forRecordID: recordID)),
              UIImage(data: data) != nil,
              (try? store.audiobookDownload(forBook: recordID, accountID: accountID)) != nil else { return }
        try? FileManager.default.createDirectory(at: cover.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cover)
    }

    /// gjuk: finished downloads with no cover (saved before build 331, or whose fetch failed) get
    /// it, one try per download per launch. `api` gives an account's client, nil while unknown —
    /// that download is tried on a later call. Never touches a row, file or place.
    func backfillCovers(api: (String) -> AudiobookshelfAPI?) async {
        for record in audiobookDownloads where record.status == .completed {
            guard let owner = record.accountID, let client = api(owner),
                  coverTried.insert(record.downloadKey).inserted else { continue }
            await saveCoverIfMissing(recordID: record.id, accountID: owner, api: client)
        }
    }

    /// Where `accountID`'s copy keeps its cover (beads_mobilemusic-pat9), inside
    /// its `bookDirectoryURL` so deleting the copy deletes it too.
    nonisolated static func coverFileURL(recordID: String, accountID: String) -> URL? {
        bookDirectoryURL(bookID: recordID, accountID: accountID)?.appendingPathComponent("cover")
    }

    /// Enqueues one book file's background download task with a Bearer token.
    /// Shared by the initial download and the 401 re-auth retry (ymf.5).
    ///
    /// `bookID` is the DB record id (which is `ep#<show>#<episode>` for an
    /// episode); the file-download URL must use the SERVER item id — the SHOW id
    /// for an episode, the record id itself for a book — via `serverItemID`.
    private func enqueueBookFileTask(bookID: String, accountID: String, ino: String, token: String?, api: AudiobookshelfAPI) {
        // Deleted while the token was fetched (Delete All, a delete): nothing to download into.
        if (try? store.audiobookDownload(forBook: bookID, accountID: accountID) == nil) == true { return }
        let serverItemID = AudiobookDownloadRecord.serverItemID(forRecordID: bookID)
        guard let url = api.fileDownloadURL(itemID: serverItemID, ino: ino) else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 300
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let task = backgroundSession.downloadTask(with: request)
        task.taskDescription = Self.bookTaskDescription(bookID: bookID, accountID: accountID, ino: ino)
        task.resume()
    }

    /// On a 401 for a book file (stale snapshot token after OS-deferral), fetch a
    /// fresh token and re-enqueue JUST that file — at most once per file — instead
    /// of failing the whole book (ymf.5). Returns false if we've already retried
    /// this file or have no API for the copy, so the caller fails it.
    @MainActor
    fileprivate func retryBookFileAfterAuth(bookID: String, accountID: String?, ino: String) async -> Bool {
        guard let accountID else { return false }
        let desc = Self.bookTaskDescription(bookID: bookID, accountID: accountID, ino: ino)
        guard !reauthedBookTasks.contains(desc),
              let api = bookAPIs[AudiobookDownloadRecord.downloadKey(id: bookID, accountID: accountID)] else { return false }
        reauthedBookTasks.insert(desc)
        let stale = await api.currentAccessToken()
        guard let fresh = await api.refreshedAccessToken(stale: stale) else { return false }
        enqueueBookFileTask(bookID: bookID, accountID: accountID, ino: ino, token: fresh, api: api)
        return true
    }

    /// Deletes `accountID`'s copy of a book: cancels its in-flight file tasks,
    /// removes its files + manifest row. Another account's copy stays (r1kr).
    public func deleteBookDownload(itemID: String, accountID: String) {
        removeDownload(id: itemID, owner: accountID)
    }

    /// A deleted account's books and episodes, in flight too (beads_mobilemusic-vlhf, Android
    /// beads_adagio-295). Another account's copy, also on the same server, and rows with no owner stay.
    func deleteAllForAccount(_ accountID: String) {
        let records: [AudiobookDownloadRecord]
        do {
            records = try store.allAudiobookDownloads()
        } catch {
            DebugLogger.shared.log("Deleted account's downloads not read, none deleted: \(type(of: error))", category: .providers)
            return
        }
        for record in records where record.accountID == accountID {
            removeDownload(id: record.id, owner: accountID)
        }
    }

    /// The storage screen's delete: the row it lists, whoever it belongs to,
    /// a row with no owner included.
    public func deleteDownload(_ record: AudiobookDownloadRecord) {
        removeDownload(id: record.id, owner: record.accountID)
    }

    /// Removes exactly the (id, owner) row, its files and its in-flight tasks.
    private func removeDownload(id: String, owner: String?) {
        cancelBookTasks(itemID: id, owner: owner)
        _ = try? store.deleteAudiobookDownload(forBook: id, accountID: owner)   // and its stored files
        // The whole directory covers a file that landed but isn't in the manifest yet.
        if let dir = Self.bookDirectoryURL(bookID: id, accountID: owner) {
            try? FileManager.default.removeItem(at: dir)
        }
        // An owned copy saved before r1kr kept its files in the old folder (removed above by
        // their stored paths); the folder itself goes once empty, never with anyone's file in it.
        if owner != nil, let old = Self.bookDirectoryURL(bookID: id, accountID: nil),
           (try? FileManager.default.contentsOfDirectory(atPath: old.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: old)
        }
        forgetBookRetryState(bookID: id, owner: owner)
        refreshAudiobookDownloads()
    }

    /// Cancels the (id, owner) copy's file tasks. A task from an older build
    /// (no account) is cancelled only when this is the one row it can belong to.
    private func cancelBookTasks(itemID: String, owner: String?) {
        let soleRow = ((try? store.audiobookDownloads(forBook: itemID)) ?? []).count == 1
        backgroundSession.getAllTasks { tasks in
            for task in tasks {
                guard let desc = task.taskDescription,
                      let parsed = Self.parseBookTaskDescription(desc),
                      parsed.bookID == itemID else { continue }
                if parsed.accountID.map({ $0 == owner }) ?? soleRow { task.cancel() }
            }
        }
    }

    /// Gives the rows saved before owners to `accountID`, the only
    /// Audiobookshelf account (beads_mobilemusic-du1o). Their files stay in
    /// `Downloads/abs/<id>/` under their stored paths. An unfinished one either
    /// has a live task (kept going by `taskRecord`) or was marked failed by
    /// `reconcileBackgroundSession`: there is no queue to restart. Logs counts
    /// only; a failure leaves every row as it was.
    func giveOwnerlessDownloads(to accountID: String) {
        do {
            let result = try store.giveOwnerlessAudiobookDownloads(to: accountID)
            guard result.given > 0 || result.kept > 0 else { return }
            DebugLogger.shared.log(
                "Gave \(result.given) earlier ABS downloads to the only ABS account; \(result.kept) kept apart (it has its own copy)",
                category: .providers
            )
            if result.given > 0 { refreshAudiobookDownloads() }
        } catch {
            DebugLogger.shared.log("Earlier ABS downloads not given: \(type(of: error))", category: .providers)
        }
    }

    /// `accountID`'s copy of a book when it is completely downloaded and on
    /// disk, else `nil` — never another account's (r1kr). Used by offline playback (mkj.2).
    public func downloadedBook(itemID: String, accountID: String) -> AudiobookDownloadRecord? {
        guard let record = try? store.audiobookDownload(forBook: itemID, accountID: accountID),
              record.status == .completed, record.allFilesPresent
        else { return nil }
        return record
    }

    /// `accountID`'s row of a book or episode in the published list, in any
    /// status, for a row's download control. `nil` with no ABS account, and
    /// for another account's copy or a row with no owner (r1kr).
    public func downloadRecord(id: String, accountID: String?) -> AudiobookDownloadRecord? {
        guard let accountID else { return nil }
        return audiobookDownloads.first { $0.id == id && $0.accountID == accountID }
    }

    /// Updates the local resume cache (`AudiobookDownloadRecord.currentTime`,
    /// beads_mobilemusic-uxi) of `accountID`'s copy — book OR episode; `itemID`
    /// is the download record's id (`book.id` for a book,
    /// `AudiobookDownloadRecord.episodeRecordID` for an episode). No-op if the
    /// account has no copy (never downloaded) — unlike `downloadedBook` this
    /// does NOT require `.completed` status, so a still-downloading item's
    /// progress isn't silently dropped either. Another account's copy keeps
    /// its own place (r1kr).
    /// Called from `AudioPlayerService.syncAudiobookProgress`, the single sync
    /// funnel already shared by pause/stop/periodic/seek — that call happens on
    /// the ~20s main-actor sync tick, so this dispatches into a `Task` and
    /// returns immediately rather than blocking the main actor on the GRDB
    /// writer queue (beads_mobilemusic-uxi review kickback). The store does a
    /// targeted UPDATE (see `NavidromeStore.updateAudiobookDownloadCurrentTime`),
    /// not a full-row save, so it never re-serializes filesJSON/chaptersJSON on
    /// this hot path. Fire-and-forget: an UPDATE racing a delete of the same
    /// copy affects 0 rows and is a harmless no-op.
    /// `@discardableResult` — production callers don't need the handle; tests
    /// await `.value` to observe the write's completion.
    /// The place is `api`'s account's and its user's: an edit to another user
    /// keeps the account, and only the user who saved it resumes at it
    /// (`AudiobookDownloadRecord.place(by:)`, beads_mobilemusic-fj7w).
    @discardableResult
    public func updateDownloadedCurrentTime(itemID: String, via api: AudiobookshelfAPI, currentTime: Double) -> Task<Void, Never> {
        let accountID = api.auth.providerID
        return inTurn { store in
            let user = AudiobookDownloadRecord.placeUser(for: await api.auth.users())
            try? await store.updateAudiobookDownloadCurrentTime(id: itemID, accountID: accountID, placeUser: user, currentTime: currentTime)
        }
    }

    /// An account is about to be saved as signed in as `users` (beads_mobilemusic-fj7w, -zytt; Android's
    /// `keepDownloadPlaces`): when that is another user, its places saved before build 319, with no
    /// user, stay `old`'s user's. Called before the edit is saved, so an edit cut short leaves them
    /// correctly kept; throws when they could not be kept, and then the edit must save nothing.
    /// Only that account's rows with no user change, and again changes nothing. Places and files are
    /// kept; an address edit by the same user changes nothing.
    func keepPlaces(of old: ABSPlaceOwner, editedTo users: [String]) async throws {
        guard old.users.first != users.first else { return }
        let user = AudiobookDownloadRecord.placeUser(for: old.users)
        let failure = await inTurn { store -> Error? in
            do {
                try await store.giveUserlessAudiobookDownloadPlaces(accountID: old.account, to: user)
                return nil
            } catch {
                return error
            }
        }.value
        if let failure { throw failure }
    }

    /// One write at a time, in the order the places were read: the newest wins (beads_mobilemusic-x28s).
    // ponytail: one line for every item; writes are tiny.
    private func inTurn<T>(_ write: @escaping @MainActor (NavidromeStore) async -> T) -> Task<T, Never> {
        let last = currentTimeWrite
        let next = Task { [store] in
            await last?.value
            return await write(store)
        }
        currentTimeWrite = Task { _ = await next.value }
        return next
    }

    // MARK: - Podcast episode downloads (E4 / 6b5.1)
    //
    // An episode is stored as an `AudiobookDownloadRecord` under the composite
    // id `AudiobookDownloadRecord.episodeRecordID(showID:episodeID:)` — same
    // table, same background-task machinery, same directory-per-record layout
    // as a book. These are thin id-composing wrappers over the book methods
    // above; no separate download engine.

    /// `accountID`'s offline copy of one episode, or `nil` if not fully downloaded.
    public func downloadedEpisode(showID: String, episodeID: String, accountID: String) -> AudiobookDownloadRecord? {
        downloadedBook(itemID: AudiobookDownloadRecord.episodeRecordID(showID: showID, episodeID: episodeID), accountID: accountID)
    }

    /// Deletes `accountID`'s copy of one episode (file + record); another account's stays.
    public func deleteEpisodeDownload(showID: String, episodeID: String, accountID: String) {
        deleteBookDownload(itemID: AudiobookDownloadRecord.episodeRecordID(showID: showID, episodeID: episodeID), accountID: accountID)
    }

    /// Auto-delete after played (6b5.4): deletes the copy of `accountID`, the
    /// account that just finished it (beads_mobilemusic-oi1h). Another
    /// account's copy, finished or in flight, and a row with no owner stay:
    /// rows are per account (r1kr), so this is `deleteEpisodeDownload`.
    func deletePlayedEpisode(showID: String, episodeID: String, accountID: String) {
        deleteEpisodeDownload(showID: showID, episodeID: episodeID, accountID: accountID)
    }

    /// Records that one file of the (bookID, accountID) copy finished
    /// downloading: stamps its `localPath` in the manifest and, when every
    /// file is present, flips the copy to `.completed`. Called from the shared
    /// download delegate with the row `taskRecord` placed the task in.
    func markBookFileComplete(bookID: String, accountID: String?, ino: String, localPath: String) {
        guard var record = try? store.audiobookDownload(forBook: bookID, accountID: accountID) else { return }
        if let idx = record.files.firstIndex(where: { $0.ino == ino }) {
            record.files[idx].localPath = localPath
        }
        record.updatedAt = Int(Date().timeIntervalSince1970)
        if record.allFilesPresent {
            record.status = .completed
            forgetBookRetryState(bookID: bookID, owner: accountID)
        }
        try? store.upsert(audiobookDownload: record)
        refreshAudiobookDownloads()
    }

    /// Marks the (bookID, accountID) copy failed (a file task errored). Best-effort.
    fileprivate func markBookFileFailed(bookID: String, accountID: String?, error: String) {
        guard var record = try? store.audiobookDownload(forBook: bookID, accountID: accountID),
              record.status != .completed else { return }
        record.status = .failed
        record.error = error
        record.updatedAt = Int(Date().timeIntervalSince1970)
        forgetBookRetryState(bookID: bookID, owner: accountID)
        try? store.upsert(audiobookDownload: record)
        refreshAudiobookDownloads()
    }

    /// Drops the copy's API + re-auth bookkeeping once it is settled
    /// (completed, failed, or deleted) so the maps don't grow unbounded (ymf.5).
    private func forgetBookRetryState(bookID: String, owner: String?) {
        bookAPIs.removeValue(forKey: AudiobookDownloadRecord.downloadKey(id: bookID, accountID: owner))
        reauthedBookTasks = reauthedBookTasks.filter {
            guard let parsed = Self.parseBookTaskDescription($0) else { return true }
            return !(parsed.bookID == bookID && parsed.accountID == owner)
        }
    }

    // MARK: - Launch reconciliation

    /// Re-attaches to the background session and reconciles in-flight tasks
    /// with the GRDB `downloads` table.
    ///
    /// Logic:
    /// - Tasks still running in the background session → leave them running;
    ///   ensure their DB row is `.downloading` and add their IDs to
    ///   `enqueuedTrackIDs`.
    /// - DB rows in `.downloading` with no corresponding live task → the
    ///   download was genuinely killed (not just backgrounded); mark `.failed`.
    func reconcileBackgroundSession() async {
        let tasks = await withCheckedContinuation { continuation in
            backgroundSession.getAllTasks { tasks in
                continuation.resume(returning: tasks)
            }
        }

        let liveTaskTrackIDs: Set<String> = Set(
            tasks.compactMap { $0.taskDescription.map(Self.trackID(fromTaskDescription:)) }
        )

        // Register live tasks in the in-memory enqueued set.
        for id in liveTaskTrackIDs {
            enqueuedTrackIDs.insert(id)
        }

        // Mark stuck rows (downloading with no live task) as failed.
        let stuck = (try? store.downloads(withStatus: .downloading)) ?? []
        var didChange = false
        for record in stuck {
            guard !liveTaskTrackIDs.contains(record.id) else { continue }
            try? store.updateDownload(
                trackID: record.id,
                status: .failed,
                error: "Interrupted — tap to retry"
            )
            didChange = true
        }
        if didChange { refreshDownloads() }

        // Same for audiobook downloads: a book stuck in .downloading with no
        // live file task (and not all files on disk) is genuinely interrupted.
        // A live task keeps its own account's copy going (r1kr); one from an
        // older build names no account and keeps every row of its id going.
        let liveBookTasks = tasks.compactMap { $0.taskDescription.flatMap(Self.parseBookTaskDescription) }
        let liveBookKeys = Set(liveBookTasks.compactMap { t in t.accountID.map { AudiobookDownloadRecord.downloadKey(id: t.bookID, accountID: $0) } })
        let olderLiveBookIDs = Set(liveBookTasks.filter { $0.accountID == nil }.map(\.bookID))
        let stuckBooks = (try? store.audiobookDownloads(withStatus: .downloading)) ?? []
        var didChangeBooks = false
        for var book in stuckBooks {
            if liveBookKeys.contains(book.downloadKey) || olderLiveBookIDs.contains(book.id) { continue }
            if book.allFilesPresent {
                book.status = .completed        // all files landed before quit
            } else {
                book.status = .failed
                book.error = "Interrupted — tap to retry"
            }
            book.updatedAt = Int(Date().timeIntervalSince1970)
            try? store.upsert(audiobookDownload: book)
            didChangeBooks = true
        }
        if didChangeBooks { refreshAudiobookDownloads() }
    }

    // MARK: - Helpers

    /// Refreshes the `downloads` published array from the store.
    private func refreshDownloads() {
        downloads = (try? store.allDownloads()) ?? []
    }

    /// Refreshes the `audiobookDownloads` published array from the store.
    func refreshAudiobookDownloads() {
        audiobookDownloads = (try? store.allAudiobookDownloads()) ?? []
    }
}

// MARK: - URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {

    /// Called when a download task finishes successfully.
    public nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let desc = downloadTask.taskDescription else { return }

        // Audiobook file? Handle on the book path and return (music logic below
        // is keyed by the single `downloads` table row).
        if let (bookID, ino, accountID) = Self.parseBookTaskDescription(desc) {
            finishBookFileDownload(bookID: bookID, accountID: accountID, ino: ino, task: downloadTask, location: location)
            return
        }
        let trackID = Self.trackID(fromTaskDescription: desc)

        // Derive the destination path from the DB record (contains the
        // correct extension from the original Track.suffix).
        let stored: String? = (try? NavidromeStore.shared.download(forTrackID: trackID))?.localPath
            ?? Self.trackFileURL(trackID: trackID, suffix: nil).flatMap(Self.storedPath(for:))
        guard let destinationURL = stored.flatMap(Self.resolveStoredPath),
              let localPath = Self.storedPath(for: destinationURL) else {
            try? FileManager.default.removeItem(at: location)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.enqueuedTrackIDs.remove(trackID)
                self.progress.removeValue(forKey: trackID)
                try? self.store.updateDownload(trackID: trackID, status: .failed, error: "Unsafe download path")
                self.refreshDownloads()
            }
            return
        }

        // Check HTTP status.
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: location)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.enqueuedTrackIDs.remove(trackID)
                self.progress.removeValue(forKey: trackID)
                try? self.store.updateDownload(
                    trackID: trackID,
                    status: .failed,
                    error: "HTTP \(http.statusCode)"
                )
                self.refreshDownloads()
            }
            return
        }

        // Move the temp file to the final destination.
        try? FileManager.default.removeItem(at: destinationURL)
        do {
            try FileManager.default.moveItem(at: location, to: destinationURL)
        } catch {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.enqueuedTrackIDs.remove(trackID)
                self.progress.removeValue(forKey: trackID)
                try? self.store.updateDownload(
                    trackID: trackID,
                    status: .failed,
                    error: error.localizedDescription
                )
                self.refreshDownloads()
            }
            return
        }

        // Deleted while it downloaded (Delete All, a delete): checked after the move, the row goes before the file.
        if Self.isRowGone(trackID: trackID) {
            try? FileManager.default.removeItem(at: destinationURL)
            Task { @MainActor [weak self] in
                self?.enqueuedTrackIDs.remove(trackID)
                self?.progress.removeValue(forKey: trackID)
            }
            return
        }

        // Apply CPUFA file protection.
        let attrs: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]
        try? FileManager.default.setAttributes(attrs, ofItemAtPath: destinationURL.path)

        // File size for resumeOffset / storage accounting.
        let fileSize = Int(Self.storedFileSize(atPath: localPath) ?? 0)

        // Clear any stale resume data since the download succeeded.
        Self.clearResumeData(forTrackID: trackID)

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.enqueuedTrackIDs.remove(trackID)
            self.progress.removeValue(forKey: trackID)
            try? self.store.updateDownload(
                trackID: trackID,
                status: .completed,
                localPath: localPath,
                resumeOffset: fileSize
            )
            self.refreshDownloads()
        }
    }

    /// Called periodically as bytes arrive — drives the `@Published progress` dictionary.
    public nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let desc = downloadTask.taskDescription else { return }
        // Book files aren't tracked in the music `progress` dict (keyed by trackID).
        if Self.parseBookTaskDescription(desc) != nil { return }
        let trackID = Self.trackID(fromTaskDescription: desc)
        let snapshot = DownloadProgress(
            bytesReceived: totalBytesWritten,
            totalBytes: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        )
        Task { @MainActor [weak self] in
            self?.progress[trackID] = snapshot
        }
    }

    /// Called when a task completes — either successfully (handled above) or
    /// with an error.  Successful completion calls `didFinishDownloadingTo`
    /// first, so by the time this fires for a success case the row is already
    /// `.completed`; we only need to handle the error path here.
    public nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }   // success handled in didFinishDownloadingTo
        guard let desc = task.taskDescription else { return }

        // Audiobook file error → mark the book failed (unless user-cancelled).
        if let (bookID, _, accountID) = Self.parseBookTaskDescription(desc) {
            let nsErr = error as NSError
            let isCancelled = nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
            if !isCancelled {
                Task { @MainActor [weak self] in
                    guard let self, let row = Self.taskRecord(bookID: bookID, accountID: accountID, store: self.store) else { return }
                    self.markBookFileFailed(bookID: bookID, accountID: row.accountID, error: error.localizedDescription)
                }
            }
            return
        }
        let trackID = Self.trackID(fromTaskDescription: desc)

        // Attempt to capture resume data from the error userInfo.
        let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data

        if let resumeData {
            Self.persistResumeData(resumeData, forTrackID: trackID)
            // A partial file of a deleted download: checked after the write, as above.
            if Self.isRowGone(trackID: trackID) { Self.clearResumeData(forTrackID: trackID) }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.enqueuedTrackIDs.remove(trackID)
            self.progress.removeValue(forKey: trackID)

            // Don't overwrite a .completed row — the success delegate was
            // called first.
            if let existing = try? self.store.download(forTrackID: trackID),
               existing.status == .completed {
                return
            }

            // Don't mark cancelled tasks as failed with a confusing message —
            // cancelDownload() already sets the error.
            let nsErr = error as NSError
            let isCancelled = nsErr.domain == NSURLErrorDomain &&
                              nsErr.code == NSURLErrorCancelled
            if !isCancelled {
                try? self.store.updateDownload(
                    trackID: trackID,
                    status: .failed,
                    error: error.localizedDescription
                )
                self.refreshDownloads()
            }
        }
    }

    /// Moves a finished book file to its on-disk home and updates the manifest.
    /// A non-2xx status fails the whole book with a clear message — EXCEPT a 401,
    /// where a snapshot token likely went stale after OS-deferral: we re-auth and
    /// re-enqueue just this file once (ymf.5), only failing if that retry can't run.
    private nonisolated func finishBookFileDownload(
        bookID: String,
        accountID: String?,
        ino: String,
        task: URLSessionDownloadTask,
        location: URL
    ) {
        // Only complete files the manifest of the task's own copy expects (r1kr). A pre-231
        // music task whose raw trackID looked like `abs#...` lands here; with no matching
        // manifest entry it is discarded rather than written over a book file. So is a task
        // from an older build that no single row can be placed for.
        guard let manifest = Self.taskRecord(bookID: bookID, accountID: accountID, store: NavidromeStore.shared),
              manifest.files.contains(where: { $0.ino == ino }) else {
            try? FileManager.default.removeItem(at: location)
            return
        }
        let owner = manifest.accountID
        if let http = task.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: location)
            if http.statusCode == 401 {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if await self.retryBookFileAfterAuth(bookID: bookID, accountID: owner, ino: ino) { return }
                    self.markBookFileFailed(bookID: bookID, accountID: owner, error: "Download failed (HTTP 401).")
                }
                return
            }
            let message = http.statusCode == 403
                ? "Download not permitted for this account."
                : "Download failed (HTTP \(http.statusCode))."
            Task { @MainActor [weak self] in
                self?.markBookFileFailed(bookID: bookID, accountID: owner, error: message)
            }
            return
        }

        guard let localPath = Self.bookFilePath(bookID: bookID, accountID: owner, ino: ino) else {
            try? FileManager.default.removeItem(at: location)
            Task { @MainActor [weak self] in
                self?.markBookFileFailed(bookID: bookID, accountID: owner, error: "Unsafe download path.")
            }
            return
        }
        let destination = URL(fileURLWithPath: localPath)
        try? FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            Task { @MainActor [weak self] in
                self?.markBookFileFailed(bookID: bookID, accountID: owner, error: error.localizedDescription)
            }
            return
        }
        // Its copy deleted meanwhile (Delete All, a delete): checked after the move, the row goes before the folder.
        // The folder goes, so a cover written later fails too. A store that can't be read keeps the file.
        if (try? NavidromeStore.shared.audiobookDownload(forBook: bookID, accountID: owner) == nil) == true {
            if let dir = Self.bookDirectoryURL(bookID: bookID, accountID: owner) { try? FileManager.default.removeItem(at: dir) }
            return
        }
        // Match music downloads' file protection.
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: localPath
        )

        Task { @MainActor [weak self] in
            self?.markBookFileComplete(bookID: bookID, accountID: owner, ino: ino, localPath: Self.storedPath(for: destination) ?? localPath)
        }
    }

    /// Called when ALL events for a background session have been delivered.
    /// Invoke the stored iOS completion handler to tell the system the app is
    /// done processing and the snapshot can be taken.
    public nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        #if os(iOS)
        Task { @MainActor [weak self] in
            self?.backgroundCompletionHandler?()
            self?.backgroundCompletionHandler = nil
        }
        #endif
    }
}
