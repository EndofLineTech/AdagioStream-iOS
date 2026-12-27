// MARK: - Persistence Architecture
// JSON/PersistenceService handles provider config and app settings (filenames in
// Constants.StorageKeys). GRDB/SQLite (this file) handles the Navidrome library
// cache (artists, albums, tracks) and the download index; the two stores are
// intentionally separate per the spike 51a decision so a library-cache wipe
// cannot affect provider configuration or user preferences.

import Foundation
import GRDB

/// Wraps a GRDB database writer providing the Navidrome library-cache schema
/// (v1: artists/albums/tracks) and the download index (v2: downloads).
///
/// **Production** — use `NavidromeStore.shared`, which opens a `DatabasePool`
/// (concurrent reads + background sync writes) at the standard Application
/// Support path, with `.completeFileProtectionUntilFirstUserAuthentication` on
/// the SQLite file and its WAL sidecars.
///
/// **Tests** — inject an in-memory `DatabaseQueue` via `init(writer:)`:
/// ```swift
/// let store = try NavidromeStore(writer: DatabaseQueue())
/// ```
///
/// The store is intentionally thin — it owns schema + migrator only.  Typed
/// record structs (Artist, Album, Track, Download conforming to
/// FetchableRecord/PersistableRecord) are added in bead a6f.9.
public final class NavidromeStore {

    // MARK: - Shared production instance

    /// Production singleton backed by a `DatabasePool` at the standard path.
    public static let shared = NavidromeStore(open: {
        try openPool(at: StorageLocation.applicationSupport
            .appendingPathComponent(Constants.appName, isDirectory: true)
            .appendingPathComponent(Constants.StorageKeys.navidromeCache))
    })

    // MARK: - Public writer

    /// The underlying GRDB writer.  Expose this so record types added in
    /// a6f.9 can perform reads and writes without the store growing a large
    /// query API surface prematurely.
    ///
    /// Opened at the first use. Throws while that fails, which it does before the first unlock
    /// (CarPlay can start the app then); the next use tries again. The file is never replaced.
    public var writer: any DatabaseWriter {
        get throws {
            try lock.withLock {
                if let opened { return opened }
                let writer = try open()
                try Self.migrator.migrate(writer)
                opened = writer
                return writer
            }
        }
    }

    private let open: () throws -> any DatabaseWriter
    private let lock = NSLock()
    private var opened: (any DatabaseWriter)?

    // MARK: - Initialisers

    init(open: @escaping () throws -> any DatabaseWriter) {
        self.open = open
    }

    /// Opens (or creates) the SQLite database at `dbURL` and hardens file-protection
    /// attributes on the database file and its WAL sidecars.
    static func openPool(at dbURL: URL) throws -> DatabasePool {
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )

        var config = Configuration()
        config.prepareDatabase { db in
            // WAL is the default for DatabasePool; set it explicitly so it is
            // visible in the config and survives a hypothetical pool swap.
            try db.execute(sql: "PRAGMA journal_mode=WAL")
        }

        let pool = try DatabasePool(path: dbURL.path, configuration: config)

        // Apply file-protection after the pool is open so the main file, WAL
        // journal, and shared-memory file all exist on disk.
        NavidromeStore.applyFileProtection(to: dbURL)
        return pool
    }

    /// Injectable initialiser — pass any `DatabaseWriter` (a `DatabaseQueue`
    /// for in-memory tests, a `DatabasePool` for production).
    public convenience init(writer: any DatabaseWriter) throws {
        self.init(open: { writer })
        _ = try self.writer
    }

    // MARK: - File-protection helpers

    /// Sets `.completeFileProtectionUntilFirstUserAuthentication` on the main
    /// SQLite file and its `.sqlite-wal` / `.sqlite-shm` sidecars.  GRDB only
    /// protects the main file by default; the sidecars must be set explicitly.
    ///
    /// GRDB names sidecars `<dbname>-wal` and `<dbname>-shm` (dash, not dot),
    /// so we derive them from the base path string rather than using URL path
    /// extension manipulation.
    private static func applyFileProtection(to dbURL: URL) {
        let basePath = dbURL.path
        let allPaths = [basePath, "\(basePath)-wal", "\(basePath)-shm"]

        let attrs: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]

        for path in allPaths where FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: path)
        }
    }

    // MARK: - Migrator

    /// Forward-only migrator shared by all instances.  Registered migrations
    /// are additive — never modify an existing migration body.
    static let migrator: DatabaseMigrator = {
        var m = DatabaseMigrator()

        // ── v1: library cache ────────────────────────────────────────────────
        m.registerMigration("createLibraryCache") { db in
            // artists
            try db.execute(sql: """
                CREATE TABLE artists (
                    id          TEXT PRIMARY KEY NOT NULL,
                    name        TEXT NOT NULL,
                    sortName    TEXT,
                    albumCount  INTEGER NOT NULL DEFAULT 0,
                    coverArt    TEXT,
                    updatedAt   INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX idx_artists_name
                    ON artists (name COLLATE NOCASE)
                """)
            try db.execute(sql: """
                CREATE INDEX idx_artists_sortName
                    ON artists (sortName COLLATE NOCASE)
                """)

            // albums
            try db.execute(sql: """
                CREATE TABLE albums (
                    id          TEXT PRIMARY KEY NOT NULL,
                    artistId    TEXT NOT NULL REFERENCES artists(id) ON DELETE CASCADE,
                    title       TEXT NOT NULL,
                    sortTitle   TEXT,
                    year        INTEGER,
                    genre       TEXT,
                    trackCount  INTEGER NOT NULL DEFAULT 0,
                    coverArt    TEXT,
                    updatedAt   INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX idx_albums_artistId ON albums (artistId)
                """)
            try db.execute(sql: """
                CREATE INDEX idx_albums_genre    ON albums (genre)
                """)
            try db.execute(sql: """
                CREATE INDEX idx_albums_year     ON albums (year)
                """)
            try db.execute(sql: """
                CREATE INDEX idx_albums_title
                    ON albums (title COLLATE NOCASE)
                """)

            // tracks
            try db.execute(sql: """
                CREATE TABLE tracks (
                    id          TEXT PRIMARY KEY NOT NULL,
                    albumId     TEXT NOT NULL REFERENCES albums(id)  ON DELETE CASCADE,
                    artistId    TEXT NOT NULL REFERENCES artists(id) ON DELETE CASCADE,
                    title       TEXT NOT NULL,
                    trackNumber INTEGER,
                    discNumber  INTEGER NOT NULL DEFAULT 1,
                    duration    INTEGER,
                    genre       TEXT,
                    bitRate     INTEGER,
                    suffix      TEXT,
                    contentType TEXT,
                    coverArt    TEXT,
                    path        TEXT,
                    updatedAt   INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX idx_tracks_albumId  ON tracks (albumId)
                """)
            try db.execute(sql: """
                CREATE INDEX idx_tracks_artistId ON tracks (artistId)
                """)
            try db.execute(sql: """
                CREATE INDEX idx_tracks_genre    ON tracks (genre)
                """)
            try db.execute(sql: """
                CREATE INDEX idx_tracks_title
                    ON tracks (title COLLATE NOCASE)
                """)
        }

        // ── v2: download index ───────────────────────────────────────────────
        // downloads has NO foreign key to tracks so it survives a library-cache
        // wipe (DROP/recreate of artists/albums/tracks).
        m.registerMigration("createDownloadIndex") { db in
            try db.execute(sql: """
                CREATE TABLE downloads (
                    id           TEXT PRIMARY KEY NOT NULL,
                    status       TEXT NOT NULL CHECK(
                                     status IN (
                                         'queued',
                                         'downloading',
                                         'paused',
                                         'completed',
                                         'failed'
                                     )
                                 ),
                    localPath    TEXT,
                    resumeOffset INTEGER NOT NULL DEFAULT 0,
                    error        TEXT,
                    createdAt    INTEGER NOT NULL,
                    updatedAt    INTEGER NOT NULL
                )
                """)
            // Partial index: active/pending downloads (scheduler hot-path).
            try db.execute(sql: """
                CREATE INDEX idx_downloads_active
                    ON downloads (status)
                    WHERE status IN ('queued', 'downloading')
                """)
            // Partial index: rows with a local file (cleanup / resume hot-path).
            try db.execute(sql: """
                CREATE INDEX idx_downloads_localPath
                    ON downloads (localPath)
                    WHERE localPath IS NOT NULL
                """)
        }

        // ── v3: denormalised artist name on tracks ───────────────────────────
        // The Subsonic song payload carries a human-readable `artist` string that
        // we previously discarded (only artistId was kept).  Storing it lets the
        // now-playing UI, queue list, and lock screen show the real artist for any
        // playback source — not just album playback where the name was threaded
        // in from the artist screen (bug c2o).  Nullable: pre-existing cached rows
        // backfill on the next library fetch.
        m.registerMigration("addTrackArtistName") { db in
            try db.execute(sql: "ALTER TABLE tracks ADD COLUMN artist TEXT")
        }

        // ── v4: Audiobookshelf cache ─────────────────────────────────────────
        // audiobooks + chapters live in this same store (one DB, not two). No
        // FK to the Navidrome tables — an unrelated media domain. chapters FKs
        // audiobooks with ON DELETE CASCADE. start/end are global-timeline
        // seconds spanning file boundaries (from ABS media.chapters[]).
        m.registerMigration("createAudiobookshelfCache") { db in
            try db.execute(sql: """
                CREATE TABLE audiobooks (
                    id            TEXT PRIMARY KEY NOT NULL,
                    libraryItemId TEXT NOT NULL,
                    libraryId     TEXT NOT NULL,
                    title         TEXT NOT NULL,
                    author        TEXT,
                    duration      REAL,
                    coverPath     TEXT,
                    currentTime   REAL NOT NULL DEFAULT 0,
                    progress      REAL NOT NULL DEFAULT 0,
                    isFinished    INTEGER NOT NULL DEFAULT 0,
                    lastUpdate    INTEGER NOT NULL DEFAULT 0,
                    updatedAt     INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX idx_audiobooks_libraryId ON audiobooks (libraryId)
                """)
            try db.execute(sql: """
                CREATE INDEX idx_audiobooks_title
                    ON audiobooks (title COLLATE NOCASE)
                """)

            try db.execute(sql: """
                CREATE TABLE chapters (
                    id     TEXT PRIMARY KEY NOT NULL,
                    bookId TEXT NOT NULL REFERENCES audiobooks(id) ON DELETE CASCADE,
                    title  TEXT NOT NULL,
                    start  REAL NOT NULL,
                    end    REAL NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX idx_chapters_bookId ON chapters (bookId)
                """)
        }

        // ── v5: Audiobookshelf offline downloads (E3 / mkj.1) ────────────────
        // One row per downloaded book. `filesJSON` is the per-file timeline
        // manifest (index, ino, startOffset, duration, localPath) so offline
        // playback rebuilds the exact same AudiobookTimeline as streaming;
        // `chaptersJSON` carries the global-timeline chapters. Kept in a
        // SEPARATE table from `downloads` (music tracks) so the two offline
        // lists never cross-contaminate. No FK to audiobooks — survives a cache
        // wipe like the music download index.
        m.registerMigration("createAudiobookDownloads") { db in
            try db.execute(sql: """
                CREATE TABLE audiobook_downloads (
                    id           TEXT PRIMARY KEY NOT NULL,
                    title        TEXT NOT NULL,
                    author       TEXT,
                    coverPath    TEXT,
                    duration     REAL,
                    status       TEXT NOT NULL CHECK(
                                     status IN (
                                         'queued',
                                         'downloading',
                                         'paused',
                                         'completed',
                                         'failed'
                                     )
                                 ),
                    filesJSON    TEXT NOT NULL,
                    chaptersJSON TEXT NOT NULL,
                    error        TEXT,
                    createdAt    INTEGER NOT NULL,
                    updatedAt    INTEGER NOT NULL
                )
                """)
        }

        // ── v6: currentTime on audiobook_downloads (beads_mobilemusic-uxi) ────
        // Local resume cache for items whose most recent play was ONLINE (the
        // offline progress queue only has an entry when the last play was
        // offline/offline-fallback). Nullable/no default — an ALTER TABLE ADD
        // COLUMN backfills every existing row with NULL, so old rows decode
        // exactly as before (currentTime == nil) with no data loss.
        m.registerMigration("addAudiobookDownloadCurrentTime") { db in
            try db.execute(sql: "ALTER TABLE audiobook_downloads ADD COLUMN currentTime REAL")
        }

        // ── v7: accountID on audiobook_downloads (beads_mobilemusic-oi1h) ─────
        // The account that downloaded the row. Nullable, no default, no
        // backfill: existing rows and their files are left as they are, and an
        // old row (no owner) is never auto-deleted.
        m.registerMigration("addAudiobookDownloadAccountID") { db in
            try db.execute(sql: "ALTER TABLE audiobook_downloads ADD COLUMN accountID TEXT")
        }

        // ── v8: one row per account (beads_mobilemusic-r1kr, Android aqd3) ────
        // Keyed by (id, accountID) so each account has its own copy. SQLite
        // can't change a primary key in place: copy every row as it is into a
        // new table, then swap. Owners, places and file paths are kept and no
        // file is touched; a row with no owner stays without one ('' as the
        // key can't hold NULL). The old key was `id` alone, so no two rows can
        // collide. GRDB runs it in one transaction: a failure leaves v7 as is.
        m.registerMigration("keyAudiobookDownloadsByAccount") { db in
            try db.execute(sql: """
                CREATE TABLE audiobook_downloads_new (
                    id           TEXT NOT NULL,
                    accountID    TEXT NOT NULL DEFAULT '',
                    title        TEXT NOT NULL,
                    author       TEXT,
                    coverPath    TEXT,
                    duration     REAL,
                    status       TEXT NOT NULL CHECK(
                                     status IN (
                                         'queued',
                                         'downloading',
                                         'paused',
                                         'completed',
                                         'failed'
                                     )
                                 ),
                    filesJSON    TEXT NOT NULL,
                    chaptersJSON TEXT NOT NULL,
                    error        TEXT,
                    createdAt    INTEGER NOT NULL,
                    updatedAt    INTEGER NOT NULL,
                    currentTime  REAL,
                    PRIMARY KEY (id, accountID)
                )
                """)
            try db.execute(sql: """
                INSERT INTO audiobook_downloads_new
                    (id, accountID, title, author, coverPath, duration, status, filesJSON, chaptersJSON, error, createdAt, updatedAt, currentTime)
                SELECT id, IFNULL(accountID, ''), title, author, coverPath, duration, status, filesJSON, chaptersJSON, error, createdAt, updatedAt, currentTime
                FROM audiobook_downloads
                """)
            try db.execute(sql: "DROP TABLE audiobook_downloads")
            try db.execute(sql: "ALTER TABLE audiobook_downloads_new RENAME TO audiobook_downloads")
        }

        // ── v9: placeUser on audiobook_downloads (beads_mobilemusic-fj7w) ─────
        // Whose place `currentTime` is: an edit to another user keeps the
        // account. Nullable, no default, no backfill: every existing place is
        // kept, with no user, which means the account's current user's. Rows
        // and files are untouched. Undo: drop the column (SQLite 3.35+); a
        // build before 319 ignores it.
        m.registerMigration("addAudiobookDownloadPlaceUser") { db in
            try db.execute(sql: "ALTER TABLE audiobook_downloads ADD COLUMN placeUser TEXT")
        }

        return m
    }()
}

// MARK: - Download record type

/// The valid status values for a download row, matching the CHECK constraint
/// in the v2 `downloads` migration.
///
/// The raw values are the exact strings stored in the database — do not
/// change them without a corresponding schema migration.
public enum DownloadStatus: String, Codable, CaseIterable {
    /// Queued and waiting for an available download slot.
    case queued
    /// Actively being transferred from the server.
    case downloading
    /// Transfer suspended (e.g. user pause or connectivity loss).
    case paused
    /// Transfer finished; `localPath` points to the on-disk file.
    case completed
    /// Transfer ended with an error; `error` carries the failure message.
    case failed
}

// MARK: - Aggregate download state (uxc.4)

/// Aggregate download state across a set of tracks (an album, a playlist).
/// Replaces the old binary "all downloaded vs. not" shown by
/// `AlbumDownloadAllButton`/`playlistDownloadAllButton` with a determinate
/// `.downloading(completed:total:)` matching per-track `TrackDownloadButton`'s
/// queued/downloading/completed/failed vocabulary — any track NOT `.completed`
/// (queued, downloading, failed, or paused) counts toward "not done yet".
public enum AggregateDownloadState: Equatable {
    /// No tracks, or none has any download activity.
    case none
    /// Some (or all, mid-transfer) tracks are downloaded; `completed` of
    /// `total` are done. Covers every in-progress mix — queued, downloading,
    /// failed, or a combination. `failed` (beads_mobilemusic-uxc kickback) is
    /// how many of the non-completed tracks are PERMANENTLY failed (not just
    /// queued/downloading) — a determinate progress bar with no failed count
    /// looked like live activity even when every remaining track was stalled
    /// on an error. `failed` never exceeds `total - completed`.
    case downloading(completed: Int, total: Int, failed: Int)
    /// Every track is `.completed`.
    case allDownloaded

    /// Derives the aggregate state from each track's current download status
    /// (`nil` = not downloaded at all). Pure — no DownloadManager/network
    /// dependency, so this is unit-testable as a truth table.
    public static func derive(statuses: [DownloadStatus?]) -> AggregateDownloadState {
        guard !statuses.isEmpty else { return .none }
        let completed = statuses.filter { $0 == .completed }.count
        if completed == statuses.count { return .allDownloaded }
        let anyActivity = statuses.contains { $0 != nil }
        guard anyActivity else { return .none }
        let failed = statuses.filter { $0 == .failed }.count
        return .downloading(completed: completed, total: statuses.count, failed: failed)
    }
}

/// A row in the `downloads` table (v2 schema).
///
/// The `id` is the Navidrome track ID — there is intentionally NO foreign key
/// to the `tracks` table so the download index survives a library-cache wipe.
///
/// Conforms to `FetchableRecord` and `PersistableRecord` using the default
/// Codable synthesis.  All column names use camelCase matching the schema
/// (GRDB maps Swift property names 1-to-1 to SQLite column names).
public struct DownloadRecord: Codable, FetchableRecord, PersistableRecord, Equatable {
    public static let databaseTableName = "downloads"

    /// Navidrome track ID (PRIMARY KEY).
    public var id: String
    /// Current lifecycle status.
    public var status: DownloadStatus
    /// Absolute path to the on-disk file; non-nil when `status == .completed`.
    public var localPath: String?
    /// Bytes already received — used to store a resume position.
    public var resumeOffset: Int
    /// Human-readable error message; non-nil when `status == .failed`.
    public var error: String?
    /// Unix timestamp (seconds) when the row was first inserted.
    public var createdAt: Int
    /// Unix timestamp (seconds) of the last status update.
    public var updatedAt: Int

    public init(
        id: String,
        status: DownloadStatus,
        localPath: String? = nil,
        resumeOffset: Int = 0,
        error: String? = nil,
        createdAt: Int,
        updatedAt: Int
    ) {
        self.id = id
        self.status = status
        self.localPath = localPath
        self.resumeOffset = resumeOffset
        self.error = error
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - Typed CRUD

extension NavidromeStore {

    // MARK: Upsert (insert or replace)

    /// Upserts an array of `Artist` records.  Each record is saved using
    /// GRDB's `save(_:)` which performs INSERT OR REPLACE based on primary key.
    public func upsert(artists: [Artist]) throws {
        try writer.write { db in
            for artist in artists { try artist.save(db) }
        }
    }

    /// Upserts an array of `Album` records.
    public func upsert(albums: [Album]) throws {
        try writer.write { db in
            for album in albums { try album.save(db) }
        }
    }

    /// Upserts an array of `Track` records.
    public func upsert(tracks: [Track]) throws {
        try writer.write { db in
            for track in tracks { try track.save(db) }
        }
    }

    // MARK: Fetch helpers

    /// Returns all albums belonging to the given artist, ordered by year then
    /// title.
    public func albums(forArtist artistId: String) throws -> [Album] {
        try writer.read { db in
            try Album
                .filter(Column("artistId") == artistId)
                .order(Column("year"), Column("title"))
                .fetchAll(db)
        }
    }

    /// Returns all tracks belonging to the given album, ordered by disc number
    /// then track number.
    public func tracks(forAlbum albumId: String) throws -> [Track] {
        try writer.read { db in
            try Track
                .filter(Column("albumId") == albumId)
                .order(Column("discNumber"), Column("trackNumber"))
                .fetchAll(db)
        }
    }

    // MARK: - Offline details for downloaded music (lu80)

    static let unknownArtistName = "Unknown Artist"
    static let unknownAlbumTitle = "Unknown Album"

    /// Saves artist, album and track rows for a track being downloaded, in one
    /// transaction (artist, album, track — the FK order). Existing artist and
    /// album rows are never replaced (insert-if-absent), so a fuller row from
    /// the library cache wins; the track row is refreshed but a nil `artist`
    /// never blanks a known one. Nothing is deleted.
    public func cacheForDownload(_ track: Track) throws {
        try writer.write { db in try Self.cacheForDownload(track, in: db) }
    }

    /// Saves details for any of `tracks` that already have a download row
    /// (`onlyDownloaded`), so downloads made before details were stored get
    /// their titles once an album/playlist loads. Tracks whose stored details
    /// already match are skipped, so a repeat load writes nothing. Existing
    /// rows are read in one query. One track failing does not stop the others
    /// (each runs in its own savepoint).
    public func cacheDownloadDetails(for tracks: [Track], onlyDownloaded: Bool) throws {
        let ids = tracks.map(\.id)
        let todo: [Track] = try writer.read { db in
            let downloaded = onlyDownloaded
                ? try String.fetchSet(db, DownloadRecord.select(Column("id")).filter(keys: ids))
                : Set(ids)
            let stored = Dictionary(
                try Track.fetchAll(db, keys: ids).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return tracks.filter { downloaded.contains($0.id) && !Self.detailsMatch($0, stored[$0.id]) }
        }
        if todo.isEmpty { return }
        try writer.write { db in
            for track in todo {
                _ = try? db.inSavepoint {
                    try Self.cacheForDownload(track, in: db)
                    return .commit
                }
            }
        }
    }

    /// True when `old` already holds everything `track` would save (a nil
    /// `artist` never blanks a known one, matching `cacheForDownload`).
    private static func detailsMatch(_ track: Track, _ old: Track?) -> Bool {
        guard let old else { return false }
        return old.albumId == track.albumId && old.artistId == track.artistId
            && old.title == track.title && old.artist == (track.artist ?? old.artist)
            && old.trackNumber == track.trackNumber && old.discNumber == track.discNumber
            && old.duration == track.duration && old.coverArt == track.coverArt
    }

    private static func cacheForDownload(_ track: Track, in db: Database) throws {
        let now = Int(Date().timeIntervalSince1970)
        let name = track.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try Artist(id: track.artistId, name: name.isEmpty ? unknownArtistName : name, updatedAt: now)
            .insert(db, onConflict: .ignore)
        try Album(id: track.albumId, artistId: track.artistId, title: unknownAlbumTitle,
                  coverArt: track.coverArt, updatedAt: now)
            .insert(db, onConflict: .ignore)
        var row = track
        if row.artist == nil, let old = try Track.fetchOne(db, key: track.id) { row.artist = old.artist }
        try row.save(db)
    }

    /// Delete All Data: clears the music library cache (artists, albums, tracks).
    /// Downloads and audiobook tables are left alone, as before.
    public func deleteMusicDetails() throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM tracks")
            try db.execute(sql: "DELETE FROM albums")
            try db.execute(sql: "DELETE FROM artists")
        }
    }

    // MARK: - Audiobookshelf CRUD (v4 schema)

    /// Upserts audiobook records (INSERT OR REPLACE by id).
    public func upsert(audiobooks: [Audiobook]) throws {
        try writer.write { db in
            for book in audiobooks { try book.save(db) }
        }
    }

    /// Replaces the full chapter set for a book. Old rows are deleted first so a
    /// re-fetch with fewer/renumbered chapters doesn't leave orphans.
    public func replaceChapters(_ chapters: [AudiobookChapter], forBook bookId: String) throws {
        try writer.write { db in
            _ = try AudiobookChapter.filter(Column("bookId") == bookId).deleteAll(db)
            for chapter in chapters { try chapter.save(db) }
        }
    }

    /// Returns all audiobooks in a library, ordered by title.
    public func audiobooks(forLibrary libraryId: String) throws -> [Audiobook] {
        try writer.read { db in
            try Audiobook
                .filter(Column("libraryId") == libraryId)
                .order(Column("title"))
                .fetchAll(db)
        }
    }

    /// Returns a book's chapters ordered by start time.
    public func chapters(forBook bookId: String) throws -> [AudiobookChapter] {
        try writer.read { db in
            try AudiobookChapter
                .filter(Column("bookId") == bookId)
                .order(Column("start"))
                .fetchAll(db)
        }
    }

    // MARK: - Audiobook download CRUD (v5 schema — E3 / mkj.1)

    /// Upserts a download record (INSERT OR REPLACE by (id, accountID)).
    public func upsert(audiobookDownload record: AudiobookDownloadRecord) throws {
        try writer.write { db in try record.save(db) }
    }

    /// `accountID`'s copy of a book or episode (`nil`: the row with no owner),
    /// or `nil` if it has none. Never another account's (beads_mobilemusic-r1kr).
    public func audiobookDownload(forBook bookId: String, accountID: String?) throws -> AudiobookDownloadRecord? {
        try writer.read { db in
            try AudiobookDownloadRecord.fetchOne(db, key: Self.audiobookDownloadKey(bookId, accountID))
        }
    }

    /// Every account's rows of one id. Only for placing a file task from an
    /// older build, which names no account (beads_mobilemusic-r1kr).
    public func audiobookDownloads(forBook bookId: String) throws -> [AudiobookDownloadRecord] {
        try writer.read { db in
            try AudiobookDownloadRecord.filter(Column("id") == bookId).fetchAll(db)
        }
    }

    /// All book download records, newest first.
    public func allAudiobookDownloads() throws -> [AudiobookDownloadRecord] {
        try writer.read { db in
            try AudiobookDownloadRecord
                .order(Column("createdAt").desc)
                .fetchAll(db)
        }
    }

    /// Book download records in the given status.
    public func audiobookDownloads(withStatus status: DownloadStatus) throws -> [AudiobookDownloadRecord] {
        try writer.read { db in
            try AudiobookDownloadRecord
                .filter(Column("status") == status.rawValue)
                .fetchAll(db)
        }
    }

    /// Targeted UPDATE of `currentTime`/`updatedAt` only (beads_mobilemusic-uxi
    /// kickback fix) — the hot ~20s playback-sync tick was doing a read +
    /// full-row `save(db)`, re-serializing filesJSON/chaptersJSON (tens of KB)
    /// through the single writer queue on every tick, alongside bulk library
    /// syncs. `filter(key:).updateAll` is a genuine SQL UPDATE ... WHERE key
    /// — 0 rows affected (never an INSERT) when `accountID` has no row of `id`,
    /// preserving the old read-then-no-op guard without the read. Uses the async writer API
    /// so a caller on the main actor (`DownloadManager.updateDownloadedCurrentTime`)
    /// doesn't block synchronously on writer-queue contention.
    /// `placeUser`: whose place it is (beads_mobilemusic-fj7w).
    public func updateAudiobookDownloadCurrentTime(id: String, accountID: String, placeUser: String?, currentTime: Double) async throws {
        let updatedAt = Int(Date().timeIntervalSince1970)
        try await writer.write { db in
            try AudiobookDownloadRecord
                .filter(key: Self.audiobookDownloadKey(id, accountID))
                .updateAll(db, Column("currentTime").set(to: currentTime), Column("placeUser").set(to: placeUser),
                           Column("updatedAt").set(to: updatedAt))
        }
    }

    /// Gives `accountID`'s places with no user (saved before build 319) to `placeUser`, its user
    /// before an edit to another one (beads_mobilemusic-fj7w). Places and files are kept.
    public func giveUserlessAudiobookDownloadPlaces(accountID: String, to placeUser: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE audiobook_downloads SET placeUser = ? WHERE accountID = ? AND placeUser IS NULL",
                           arguments: [placeUser, accountID])
        }
    }

    /// Deletes `accountID`'s copy (`nil`: the row with no owner) and every
    /// on-disk file in its manifest; another account's copy stays
    /// (beads_mobilemusic-r1kr). Returns the deleted row, `nil` if there was none.
    @discardableResult
    public func deleteAudiobookDownload(forBook bookId: String, accountID: String?) throws -> AudiobookDownloadRecord? {
        let record: AudiobookDownloadRecord? = try writer.write { db in
            guard let record = try AudiobookDownloadRecord.fetchOne(db, key: Self.audiobookDownloadKey(bookId, accountID)) else { return nil }
            try record.delete(db)
            return record
        }
        for path in record?.files.compactMap(\.localPath) ?? [] {
            DownloadManager.removeStoredFile(atPath: path)   // gnm.2: containment-checked
        }
        return record
    }

    /// Delete All My Data: every book and episode row, of every account and of none. The files go with
    /// the downloads folder (`DownloadManager.deleteAll`).
    public func deleteAllAudiobookDownloads() throws {
        try writer.write { db in _ = try AudiobookDownloadRecord.deleteAll(db) }
    }

    /// Gives every row with no owner (saved before owners) to `accountID`, the
    /// only Audiobookshelf account (beads_mobilemusic-du1o, Android m4no). Only
    /// the owner changes: file paths are stored in the row, so files, place
    /// and status stay. OR IGNORE: a row whose item `accountID` already has
    /// its own copy of is skipped, so that copy is never overwritten and the
    /// ownerless one stays. One transaction; a second run gives nothing more.
    /// `kept` is the ownerless rows left.
    public func giveOwnerlessAudiobookDownloads(to accountID: String) throws -> (given: Int, kept: Int) {
        try writer.write { db in
            try db.execute(sql: "UPDATE OR IGNORE audiobook_downloads SET accountID = ? WHERE accountID = ''", arguments: [accountID])
            let given = db.changesCount
            let kept = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM audiobook_downloads WHERE accountID = ''") ?? 0
            return (given, kept)
        }
    }

    /// The `audiobook_downloads` key of one account's copy; no owner is stored as ''.
    private static func audiobookDownloadKey(_ id: String, _ accountID: String?) -> [String: (any DatabaseValueConvertible)?] {
        ["id": id, "accountID": accountID ?? ""]
    }

    // MARK: - Download CRUD (v2 schema)

    /// Upserts a `DownloadRecord` — inserts a new row or replaces an existing
    /// row with the same `id`.
    public func upsert(download: DownloadRecord) throws {
        try writer.write { db in
            try download.save(db)
        }
    }

    /// Returns the `DownloadRecord` for the given track ID, or `nil` if not found.
    public func download(forTrackID trackID: String) throws -> DownloadRecord? {
        try writer.read { db in
            try DownloadRecord.fetchOne(db, key: trackID)
        }
    }

    /// Returns all download rows, ordered by creation time ascending.
    public func allDownloads() throws -> [DownloadRecord] {
        try writer.read { db in
            try DownloadRecord
                .order(Column("createdAt"))
                .fetchAll(db)
        }
    }

    /// Returns all download rows matching the given status, ordered by creation
    /// time ascending.
    public func downloads(withStatus status: DownloadStatus) throws -> [DownloadRecord] {
        try writer.read { db in
            try DownloadRecord
                .filter(Column("status") == status.rawValue)
                .order(Column("createdAt"))
                .fetchAll(db)
        }
    }

    /// Updates the status (and optionally localPath, error, resumeOffset) of an
    /// existing download row.  The `updatedAt` timestamp is always set to the
    /// current Unix epoch seconds.
    ///
    /// If no row exists for `trackID` this is a no-op (returns without throwing).
    public func updateDownload(
        trackID: String,
        status: DownloadStatus,
        localPath: String? = nil,
        error: String? = nil,
        resumeOffset: Int? = nil
    ) throws {
        let now = Int(Date().timeIntervalSince1970)
        try writer.write { db in
            guard var record = try DownloadRecord.fetchOne(db, key: trackID) else {
                return
            }
            record.status = status
            if let localPath { record.localPath = localPath }
            if let error { record.error = error }
            if let resumeOffset { record.resumeOffset = resumeOffset }
            record.updatedAt = now
            try record.save(db)
        }
    }

    /// Deletes the download row for the given track ID.  Idempotent — missing
    /// rows are silently ignored.
    public func deleteDownload(forTrackID trackID: String) throws {
        try writer.write { db in
            _ = try DownloadRecord.deleteOne(db, key: trackID)
        }
    }

    /// Returns the total number of bytes stored across all completed downloads,
    /// computed from the file sizes on disk.  Rows without a `localPath` or
    /// whose file no longer exists contribute 0.
    public func totalDownloadedBytes() throws -> Int64 {
        let records = try downloads(withStatus: .completed)
        return records.reduce(Int64(0)) { total, record in
            guard let path = record.localPath else { return total }
            return total + (DownloadManager.storedFileSize(atPath: path) ?? 0)   // gnm.5: containment-checked
        }
    }

    /// Deletes every download row and the associated on-disk files.
    ///
    /// Files that fail to delete are silently ignored (the row is still removed).
    public func deleteAllDownloads() throws {
        let records = try allDownloads()
        for record in records {
            if let path = record.localPath {
                DownloadManager.removeStoredFile(atPath: path)   // gnm.2: containment-checked
            }
        }
        try writer.write { db in
            _ = try DownloadRecord.deleteAll(db)
        }
    }
}
