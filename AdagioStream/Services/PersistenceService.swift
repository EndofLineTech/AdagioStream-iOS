import Combine
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Something is stored, but the app can't use it. That is not "nothing stored": it must
/// not be replaced.
public enum StoredDataProblem {
    /// It can't be read, for example before the first unlock after a restart.
    case locked
    /// It was read, but this version of the app doesn't understand it.
    case undecodable

    init(_ error: Error) { self = error is DecodingError ? .undecodable : .locked }

    /// `what` is a plural, such as "playlists".
    public func message(for what: String) -> String {
        #if os(tvOS) // no lock and no Delete All My Data
        switch self {
        case .locked: return "Your \(what) can't be read right now. Try again."
        case .undecodable: return "Your \(what) can't be read by this version of the app. Update the app."
        }
        #else
        switch self {
        case .locked: // parity-e7i: as on Android, which can't tell a lost key from a passing failure
            return "Your \(what) can't be read right now. Restart your phone and try again. "
                + "If this keeps happening, start over with Settings → Advanced → Delete All My Data."
        case .undecodable:
            return "Your \(what) can't be read by this version of the app. Update the app, "
                + "or start over with Settings → Advanced → Delete All My Data."
        }
        #endif
    }
}

extension NotificationCenter {
    /// Fires when data that was `.locked` may be readable: read it again.
    @MainActor
    static var storedDataMayBeReadable: AnyPublisher<Notification, Never> {
        #if canImport(UIKit)
        `default`.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .merge(with: `default`.publisher(for: UIScene.willEnterForegroundNotification))
            .eraseToAnyPublisher()
        #else
        Empty().eraseToAnyPublisher()
        #endif
    }
}

/// JSON-on-disk persistence service for app data. Files live under
/// `<application support>/Adagio Stream/<filename>`. The path is
/// byte-identical to the pre-extraction iOS implementation; renaming the
/// directory orphans existing user data.
public actor PersistenceService {
    public static let shared = PersistenceService()

    private let baseDirectory: URL
    /// Files that were read but can't be decoded. Replacing or deleting one keeps a copy.
    private var damaged: Set<String> = []
    /// Kept on this device only: out of iCloud and computer backups, also their copies.
    private static let deviceOnly: Set<String> = [Constants.StorageKeys.channelIDs]

    private init() {
        let appSupport = StorageLocation.applicationSupport
        baseDirectory = appSupport.appendingPathComponent(Constants.appName, isDirectory: true)

        // One-time migration from old "MobileMusic" directory.
        let oldDirectory = appSupport.appendingPathComponent("MobileMusic", isDirectory: true)
        if FileManager.default.fileExists(atPath: oldDirectory.path),
           !FileManager.default.fileExists(atPath: baseDirectory.path) {
            try? FileManager.default.moveItem(at: oldDirectory, to: baseDirectory)
        }

        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
    }

    /// JSON-encodes `value` and writes it atomically. Throws on encode or
    /// write failure.
    public func save<T: Codable>(_ value: T, to filename: String) throws {
        let url = baseDirectory.appendingPathComponent(filename)
        let data = try JSONEncoder().encode(value)
        try keepCopyIfDamaged(filename)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if Self.deviceOnly.contains(filename) { try Self.excludeFromBackup(url) } // the write made a new file
        damaged.remove(filename)
    }

    private static func excludeFromBackup(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// JSON-decodes the file at `filename`. Throws on read or decode failure.
    public func load<T: Codable>(from filename: String) throws -> T {
        let url = baseDirectory.appendingPathComponent(filename)
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Nil only when nothing is stored. Throws when the file is there but can't be read or
    /// decoded (see `StoredDataProblem`), so the caller doesn't save over it.
    static func stored<T: Decodable>(at url: URL) throws -> T? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Nil when nothing is stored, or when the file is damaged for good: the next `save` or
    /// `delete` keeps a copy of it. Throws when it can't be read for the moment; then it must
    /// not be saved over.
    func stored<T: Decodable>(in filename: String) throws -> T? {
        do {
            let value: T? = try Self.stored(at: baseDirectory.appendingPathComponent(filename))
            damaged.remove(filename)
            return value
        } catch is DecodingError {
            damaged.insert(filename)
            return nil
        }
    }

    func isDamaged(_ filename: String) -> Bool { damaged.contains(filename) }

    private func keepCopyIfDamaged(_ filename: String) throws {
        guard damaged.contains(filename), fileExists(filename) else { return }
        try copyDamagedFile(at: baseDirectory.appendingPathComponent(filename))
    }

    /// Keeps the damaged file at `url` under another name, until `deleteSetAsideFiles`.
    nonisolated func copyDamagedFile(at url: URL) throws {
        let copy = baseDirectory.appendingPathComponent("\(url.lastPathComponent).\(UUID().uuidString).unreadable")
        try FileManager.default.copyItem(at: url, to: copy)
        if Self.deviceOnly.contains(url.lastPathComponent) { try Self.excludeFromBackup(copy) }
    }

    /// Moves `url`, a file that stays unreadable, aside like a damaged one, until `deleteSetAsideFiles`.
    nonisolated func setAsideFile(at url: URL) throws {
        try FileManager.default.moveItem(at: url, to: baseDirectory.appendingPathComponent("\(url.lastPathComponent).\(UUID().uuidString).unreadable"))
    }

    /// Only for Delete All My Data.
    /// False when one is still there (parity-nhb).
    @discardableResult
    func deleteSetAsideFiles() -> Bool {
        let files = try? FileManager.default.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil)
        var removed = true
        for file in files ?? [] where file.pathExtension == "unreadable" {
            removed = (try? FileManager.default.removeItem(at: file)) != nil && removed
        }
        return removed
    }

    /// `load` without waiting for the actor, nil on any error. Safe next to a
    /// save, which replaces the file atomically.
    nonisolated func loadNow<T: Decodable>(from filename: String) -> T? {
        (try? Data(contentsOf: baseDirectory.appendingPathComponent(filename))).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    /// Loads `filename` returning `defaultValue` on any error (file missing,
    /// decode failure, etc.). Convenient for first-launch defaults.
    public func loadOrDefault<T: Codable>(from filename: String, default defaultValue: T) -> T {
        (try? load(from: filename) as T) ?? defaultValue
    }

    /// Removes the file at `filename`. Keeps a copy of a damaged one, and the file itself if
    /// that fails, unless `keepingCopy` is false. Idempotent — missing file is a no-op.
    public func delete(_ filename: String, keepingCopy: Bool = true) {
        if keepingCopy, (try? keepCopyIfDamaged(filename)) == nil { return }
        try? FileManager.default.removeItem(at: baseDirectory.appendingPathComponent(filename))
        damaged.remove(filename)
    }

    /// True if a file exists at `filename` inside the base directory.
    public func fileExists(_ filename: String) -> Bool {
        FileManager.default.fileExists(atPath: baseDirectory.appendingPathComponent(filename).path)
    }

    /// Returns the absolute path of the base directory. Public so tests
    /// can verify path stability across launches.
    public func baseDirectoryURL() -> URL {
        baseDirectory
    }
}
