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

    /// The ABS API per in-flight book, so a background file task that 401s can
    /// re-fetch a fresh token and re-enqueue itself (ymf.5). Keyed by bookID.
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

    /// `Downloads/abs/<bookID>/`, or nil for an empty ID.
    nonisolated static func bookDirectoryURL(bookID: String) -> URL? {
        guard let id = safeFileName(bookID) else { return nil }
        let url = downloadsDirectory()
            .appendingPathComponent("abs", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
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
    public func totalDownloadedBytes() -> Int64 {
        (try? store.totalDownloadedBytes()) ?? 0
    }

    /// Deletes all download rows, on-disk files, and resume data blobs.
    public func clearAllDownloads() {
        enqueuedTrackIDs.removeAll()
        progress.removeAll()

        backgroundSession.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }

        // Clear all persisted resume data files.
        let rdDir = Self.resumeDataDirectory()
        if let files = try? FileManager.default.contentsOfDirectory(
            at: rdDir,
            includingPropertiesForKeys: nil
        ) {
            files.forEach { try? FileManager.default.removeItem(at: $0) }
        }

        try? store.deleteAllDownloads()
        refreshDownloads()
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

    /// taskDescription marker for a book file: `abs#<bookId>#<ino>`. Music tasks
    /// use the bare trackID, so the `abs#` prefix cleanly disambiguates the two
    /// in the shared URLSession delegate.
    ///
    /// The `bookId` and `ino` components are percent-encoded so a `#` inside them
    /// (an EPISODE record id is `ep#<show>#<episode>`) doesn't collide with the
    /// `#` field separator. A book's plain `li_...` id and a numeric `ino` contain
    /// no reserved characters, so they encode to themselves — book task
    /// descriptions stay byte-identical (no in-flight/resumed-task migration).
    nonisolated static func bookTaskDescription(bookID: String, ino: String) -> String {
        "abs#\(encodeTaskComponent(bookID))#\(encodeTaskComponent(ino))"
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

    /// Parses a book-file taskDescription back into `(bookID, ino)`, or `nil`
    /// when the description is a plain music trackID.
    nonisolated static func parseBookTaskDescription(_ desc: String) -> (bookID: String, ino: String)? {
        guard desc.hasPrefix("abs#"), !desc.hasPrefix(musicTaskPrefix) else { return nil }
        let parts = desc.dropFirst(4).split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        return (decodeTaskComponent(String(parts[0])), decodeTaskComponent(String(parts[1])))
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

    /// On-disk path for one book file. Books live under `Downloads/abs/<bookId>/`
    /// so a whole book deletes as a directory and never collides with music.
    nonisolated static func bookFilePath(bookID: String, ino: String) -> String? {
        guard let dir = bookDirectoryURL(bookID: bookID),
              let inoName = safeFileName(ino) else { return nil }
        let url = dir.appendingPathComponent("\(inoName).audio")
        return isInsideDownloads(url) ? url.path : nil
    }

    /// Starts downloading every file of a book. `files` carry the global
    /// `startOffset`/`duration` from the streaming session joined with each
    /// file's `ino`; the manifest is persisted immediately so a relaunch can
    /// reconcile in-flight file tasks and offline playback can rebuild the
    /// timeline. Completed / in-progress books are a no-op.
    public func downloadBook(
        itemID: String,
        title: String,
        author: String?,
        coverPath: String?,
        duration: Double?,
        files: [AudiobookDownloadFile],
        chapters: [AudiobookChapter],
        via api: AudiobookshelfAPI
    ) {
        guard !files.isEmpty else { return }

        if let existing = try? store.audiobookDownload(forBook: itemID),
           existing.status == .completed || existing.status == .downloading {
            return
        }

        // Ensure the book directory exists.
        guard let bookDir = Self.bookDirectoryURL(bookID: itemID),
              files.allSatisfy({ Self.bookFilePath(bookID: itemID, ino: $0.ino) != nil }) else {
            return
        }
        try? FileManager.default.createDirectory(at: bookDir, withIntermediateDirectories: true)

        let now = Int(Date().timeIntervalSince1970)
        let record = AudiobookDownloadRecord(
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
            accountID: api.auth.providerID  // the owner: only its auto-delete removes this copy (oi1h)
        )
        try? store.upsert(audiobookDownload: record)
        refreshAudiobookDownloads()

        // Keep the API so a 401'd file task can re-auth and re-enqueue (ymf.5).
        bookAPIs[itemID] = api

        // Fetch a live token once, then enqueue a task per file with the Bearer
        // header. Token-in-header keeps short-lived JWTs out of URLs/logs.
        Task { @MainActor in
            let token = await api.currentAccessToken()
            for file in files {
                self.enqueueBookFileTask(bookID: itemID, ino: file.ino, token: token, api: api)
            }
        }
    }

    /// Enqueues one book file's background download task with a Bearer token.
    /// Shared by the initial download and the 401 re-auth retry (ymf.5).
    ///
    /// `bookID` is the DB record id (which is `ep#<show>#<episode>` for an
    /// episode); the file-download URL must use the SERVER item id — the SHOW id
    /// for an episode, the record id itself for a book — via `serverItemID`.
    private func enqueueBookFileTask(bookID: String, ino: String, token: String?, api: AudiobookshelfAPI) {
        let serverItemID = AudiobookDownloadRecord.serverItemID(forRecordID: bookID)
        guard let url = api.fileDownloadURL(itemID: serverItemID, ino: ino) else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 300
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let task = backgroundSession.downloadTask(with: request)
        task.taskDescription = Self.bookTaskDescription(bookID: bookID, ino: ino)
        task.resume()
    }

    /// On a 401 for a book file (stale snapshot token after OS-deferral), fetch a
    /// fresh token and re-enqueue JUST that file — at most once per file — instead
    /// of failing the whole book (ymf.5). Returns false if we've already retried
    /// this file or have no API for the book, so the caller fails it.
    @MainActor
    fileprivate func retryBookFileAfterAuth(bookID: String, ino: String) async -> Bool {
        let desc = Self.bookTaskDescription(bookID: bookID, ino: ino)
        guard !reauthedBookTasks.contains(desc), let api = bookAPIs[bookID] else { return false }
        reauthedBookTasks.insert(desc)
        let stale = await api.currentAccessToken()
        guard let fresh = await api.refreshedAccessToken(stale: stale) else { return false }
        enqueueBookFileTask(bookID: bookID, ino: ino, token: fresh, api: api)
        return true
    }

    /// Deletes a downloaded book: cancels any in-flight file tasks, removes the
    /// on-disk directory + manifest row.
    public func deleteBookDownload(itemID: String) {
        cancelBookTasks(itemID: itemID)
        // Remove the whole book directory (covers files not yet in the manifest).
        if let bookDir = Self.bookDirectoryURL(bookID: itemID) {
            try? FileManager.default.removeItem(at: bookDir)
        }
        try? store.deleteAudiobookDownload(forBook: itemID)
        forgetBookRetryState(bookID: itemID)
        refreshAudiobookDownloads()
    }

    private func cancelBookTasks(itemID: String) {
        backgroundSession.getAllTasks { tasks in
            for task in tasks {
                if let desc = task.taskDescription,
                   Self.parseBookTaskDescription(desc)?.bookID == itemID {
                    task.cancel()
                }
            }
        }
    }

    /// The offline `AudiobookTimeline` for a fully-downloaded book, or `nil` if
    /// the book isn't completely downloaded. Used by offline playback (mkj.2).
    public func downloadedBook(itemID: String) -> AudiobookDownloadRecord? {
        guard let record = try? store.audiobookDownload(forBook: itemID),
              record.status == .completed, record.allFilesPresent
        else { return nil }
        return record
    }

    /// True when a book is fully downloaded and present on disk.
    public func isBookDownloaded(itemID: String) -> Bool {
        downloadedBook(itemID: itemID) != nil
    }

    /// Updates the local resume cache (`AudiobookDownloadRecord.currentTime`,
    /// beads_mobilemusic-uxi) for a downloaded item — book OR episode; `itemID`
    /// is the download record's id (`book.id` for a book,
    /// `AudiobookDownloadRecord.episodeRecordID` for an episode). No-op if the
    /// item has no download record (never downloaded) — unlike
    /// `downloadedBook(itemID:)` this does NOT require `.completed` status, so
    /// a still-downloading item's progress isn't silently dropped either.
    /// Called from `AudioPlayerService.syncAudiobookProgress`, the single sync
    /// funnel already shared by pause/stop/periodic/seek — that call happens on
    /// the ~20s main-actor sync tick, so this dispatches into a `Task` and
    /// returns immediately rather than blocking the main actor on the GRDB
    /// writer queue (beads_mobilemusic-uxi review kickback). The store does a
    /// targeted UPDATE (see `NavidromeStore.updateAudiobookDownloadCurrentTime`),
    /// not a full-row save, so it never re-serializes filesJSON/chaptersJSON on
    /// this hot path, and it's a no-op when there's no record for `itemID`.
    /// Fire-and-forget: this can race a concurrent `deleteBookDownload` for the
    /// same item — an UPDATE against an already-deleted row affects 0 rows and
    /// is a harmless no-op, so no ordering between the two is needed.
    /// `@discardableResult` — production callers don't need the handle; tests
    /// await `.value` to observe the write's completion.
    @discardableResult
    public func updateDownloadedCurrentTime(itemID: String, currentTime: Double) -> Task<Void, Never> {
        // One write at a time, in the order the places were read: the newest wins (beads_mobilemusic-x28s).
        // ponytail: one line for every item; writes are tiny.
        let write = Task { [currentTimeWrite, store] in
            await currentTimeWrite?.value
            try? await store.updateAudiobookDownloadCurrentTime(id: itemID, currentTime: currentTime)
        }
        currentTimeWrite = write
        return write
    }

    // MARK: - Podcast episode downloads (E4 / 6b5.1)
    //
    // An episode is stored as an `AudiobookDownloadRecord` under the composite
    // id `AudiobookDownloadRecord.episodeRecordID(showID:episodeID:)` — same
    // table, same background-task machinery, same directory-per-record layout
    // as a book. These are thin id-composing wrappers over the book methods
    // above; no separate download engine.

    /// The offline record for one episode, or `nil` if not fully downloaded.
    public func downloadedEpisode(showID: String, episodeID: String) -> AudiobookDownloadRecord? {
        downloadedBook(itemID: AudiobookDownloadRecord.episodeRecordID(showID: showID, episodeID: episodeID))
    }

    /// True when the given episode is fully downloaded and present on disk.
    public func isEpisodeDownloaded(showID: String, episodeID: String) -> Bool {
        downloadedEpisode(showID: showID, episodeID: episodeID) != nil
    }

    /// Deletes one episode's download (file + record).
    public func deleteEpisodeDownload(showID: String, episodeID: String) {
        deleteBookDownload(itemID: AudiobookDownloadRecord.episodeRecordID(showID: showID, episodeID: episodeID))
    }

    /// Auto-delete after played (6b5.4): deletes the episode's download only
    /// when `accountID`, the account that just finished it, owns it
    /// (beads_mobilemusic-oi1h). Accounts can share an episode id and the row is
    /// the one copy on the device; a row with no owner is kept. The owner is
    /// checked before cancelling a download in progress (another owner's keeps
    /// going) and again in the write that deletes the row.
    func deletePlayedEpisode(showID: String, episodeID: String, accountID: String) {
        let id = AudiobookDownloadRecord.episodeRecordID(showID: showID, episodeID: episodeID)
        guard (try? store.audiobookDownload(forBook: id))?.accountID == accountID else { return }
        cancelBookTasks(itemID: id)
        guard let record = try? store.deleteAudiobookDownload(forBook: id, ownedBy: accountID) else { return }
        for path in record.files.compactMap(\.localPath) { Self.removeStoredFile(atPath: path) }
        if let dir = Self.bookDirectoryURL(bookID: id) { try? FileManager.default.removeItem(at: dir) }
        forgetBookRetryState(bookID: id)
        refreshAudiobookDownloads()
    }

    /// Records that one book file finished downloading: stamps its `localPath`
    /// in the manifest and, when every file is present, flips the book to
    /// `.completed`. Called from the shared download delegate.
    func markBookFileComplete(bookID: String, ino: String, localPath: String) {
        guard var record = try? store.audiobookDownload(forBook: bookID) else { return }
        if let idx = record.files.firstIndex(where: { $0.ino == ino }) {
            record.files[idx].localPath = localPath
        }
        record.updatedAt = Int(Date().timeIntervalSince1970)
        if record.allFilesPresent {
            record.status = .completed
            forgetBookRetryState(bookID: bookID)
        }
        try? store.upsert(audiobookDownload: record)
        refreshAudiobookDownloads()
    }

    /// Marks a book download failed (a file task errored). Best-effort.
    fileprivate func markBookFileFailed(bookID: String, error: String) {
        guard var record = try? store.audiobookDownload(forBook: bookID),
              record.status != .completed else { return }
        record.status = .failed
        record.error = error
        record.updatedAt = Int(Date().timeIntervalSince1970)
        forgetBookRetryState(bookID: bookID)
        try? store.upsert(audiobookDownload: record)
        refreshAudiobookDownloads()
    }

    /// Drops the per-book API + re-auth bookkeeping once the book is settled
    /// (completed, failed, or deleted) so the maps don't grow unbounded (ymf.5).
    private func forgetBookRetryState(bookID: String) {
        bookAPIs.removeValue(forKey: bookID)
        let prefix = Self.bookTaskDescription(bookID: bookID, ino: "")
        reauthedBookTasks = reauthedBookTasks.filter { !$0.hasPrefix(prefix) }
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
        let liveBookIDs = Set(tasks.compactMap {
            $0.taskDescription.flatMap { Self.parseBookTaskDescription($0)?.bookID }
        })
        let stuckBooks = (try? store.audiobookDownloads(withStatus: .downloading)) ?? []
        var didChangeBooks = false
        for var book in stuckBooks {
            if liveBookIDs.contains(book.id) { continue }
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
        if let (bookID, ino) = Self.parseBookTaskDescription(desc) {
            finishBookFileDownload(bookID: bookID, ino: ino, task: downloadTask, location: location)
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
        if let (bookID, _) = Self.parseBookTaskDescription(desc) {
            let nsErr = error as NSError
            let isCancelled = nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
            if !isCancelled {
                Task { @MainActor [weak self] in
                    self?.markBookFileFailed(bookID: bookID, error: error.localizedDescription)
                }
            }
            return
        }
        let trackID = Self.trackID(fromTaskDescription: desc)

        // Attempt to capture resume data from the error userInfo.
        let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data

        if let resumeData {
            Self.persistResumeData(resumeData, forTrackID: trackID)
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
        ino: String,
        task: URLSessionDownloadTask,
        location: URL
    ) {
        // Only complete files the manifest actually expects. A pre-231 music task whose
        // raw trackID looked like `abs#...` lands here; with no matching manifest entry
        // it is discarded rather than written over a book file.
        guard let manifest = try? NavidromeStore.shared.audiobookDownload(forBook: bookID),
              manifest.files.contains(where: { $0.ino == ino }) else {
            try? FileManager.default.removeItem(at: location)
            return
        }
        if let http = task.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: location)
            if http.statusCode == 401 {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if await self.retryBookFileAfterAuth(bookID: bookID, ino: ino) { return }
                    self.markBookFileFailed(bookID: bookID, error: "Download failed (HTTP 401).")
                }
                return
            }
            let message = http.statusCode == 403
                ? "Download not permitted for this account."
                : "Download failed (HTTP \(http.statusCode))."
            Task { @MainActor [weak self] in
                self?.markBookFileFailed(bookID: bookID, error: message)
            }
            return
        }

        guard let localPath = Self.bookFilePath(bookID: bookID, ino: ino) else {
            try? FileManager.default.removeItem(at: location)
            Task { @MainActor [weak self] in
                self?.markBookFileFailed(bookID: bookID, error: "Unsafe download path.")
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
                self?.markBookFileFailed(bookID: bookID, error: error.localizedDescription)
            }
            return
        }
        // Match music downloads' file protection.
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: localPath
        )

        Task { @MainActor [weak self] in
            self?.markBookFileComplete(bookID: bookID, ino: ino, localPath: Self.storedPath(for: destination) ?? localPath)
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
