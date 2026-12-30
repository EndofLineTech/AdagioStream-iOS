import Combine
import Foundation
import SwiftUI

/// Lightweight summary of a newly-added provider, surfaced by
/// `ProviderManager.newProviderInfo` so consuming UIs can render a
/// "provider added — X groups, Y channels" toast.
public struct NewProviderInfo: Identifiable {
    public let id = UUID()
    public let providerName: String
    public let groupCount: Int
    public let channelCount: Int
}

/// Where the account list is stored: the Keychain, or a stand-in in tests.
struct ProviderStore {
    var read: @MainActor () async throws -> Data?
    var save: @MainActor (Data) throws -> Void
    /// Sets aside each stored account list that is not a list, keeping a copy; see
    /// `KeychainService.setAside`. One that is a list stays.
    var setAside: @MainActor () throws -> Void
    /// parity-373: this device's own copy of the list as last read or saved, which iCloud never
    /// syncs or removes, so a list gone from iCloud can be told from no accounts. Nil deletes it.
    var readCopy: @MainActor () throws -> Data?
    var saveCopy: @MainActor (Data?) throws -> Void

    /// The Keychain.
    init() {
        read = { try KeychainService.read(for: Constants.StorageKeys.providers) }
        save = { try KeychainService.save($0, for: Constants.StorageKeys.providers) }
        setAside = Self.keychainSetAside
        readCopy = { try KeychainService.read(for: Constants.StorageKeys.providersOnThisDevice) }
        saveCopy = { data in
            guard let data else { return KeychainService.delete(for: Constants.StorageKeys.providersOnThisDevice) }
            try KeychainService.save(data, for: Constants.StorageKeys.providersOnThisDevice, deviceOnly: true)
        }
    }

    /// A stand-in. Without `readCopy` and `saveCopy` its copy is kept in memory.
    init(
        read: @escaping @MainActor () async throws -> Data?,
        save: @escaping @MainActor (Data) throws -> Void,
        setAside: @escaping @MainActor () throws -> Void = Self.keychainSetAside,
        readCopy: (@MainActor () throws -> Data?)? = nil,
        saveCopy: (@MainActor (Data?) throws -> Void)? = nil
    ) {
        self.read = read
        self.save = save
        self.setAside = setAside
        let memory = Memory()
        self.readCopy = readCopy ?? { memory.data }
        self.saveCopy = saveCopy ?? { memory.data = $0 }
    }

    private final class Memory { var data: Data? }

    static let keychainSetAside: @MainActor () throws -> Void = {
        try KeychainService.setAside(Constants.StorageKeys.providers) { AccountList.decode($0) != nil }
    }
}

public typealias StoredAccountsProblem = StoredDataProblem

/// App-wide provider + channel state. Owns the persisted provider list
/// (Keychain), channel materialization from each provider, EPG merge,
/// favorite + group preferences, and downstream metadata service hooks.
@MainActor
public final class ProviderManager: ObservableObject {
    public static let shared = ProviderManager()

    @Published public var providers: [Provider] = []
    @Published public var newProviderInfo: NewProviderInfo?
    @Published public var channels: [Channel] = []
    /// Derived from `epgByProvider`: each provider's entries under
    /// `"<providerID>:<epgID>"`, plus shared entries under the bare id.
    /// Read through `[String: [EPGEntry]].entries(for:)`.
    @Published public private(set) var epgData: [String: [EPGEntry]] = [:]
    private var epgByProvider: [UUID: [String: [EPGEntry]]] = [:]
    /// Short guides fetched on tune, per account and guide id. Kept apart from
    /// `epgByProvider` so a full refresh (which replaces that) doesn't lose the
    /// short guide of a channel the full guide doesn't cover.
    private var shortEPGByProvider: [UUID: [String: [EPGEntry]]] = [:]
    /// Fires when the next short-guide programme ends.
    private var shortEPGExpiry: Task<Void, Never>?
    /// Test seam: the clock that decides which short-guide programmes have ended.
    var epgNow: () -> Date = { Date() }
    @Published public var isLoading = false
    /// beads_mobilemusic-36v8 (parity-7ps, as Android #210): an account failed and waits for its retry, while the
    /// others' channels are already shown. False again when its channels are in, set right after they publish, or
    /// when the retry failed. The startup station and the car resume wait for it only while theirs is missing.
    @Published public private(set) var isRetryingAccounts = false
    /// Test seam: the pause before a failed account is tried again.
    var channelRetryDelay: Duration = .seconds(2)
    @Published public var error: String?
    /// Channel-load-only error signal (beads_mobilemusic-uxf). `error` above is
    /// shared by unrelated background writers (favorite/group-order saves)
    /// and is only cleared at `loadChannels()` entry, so a
    /// stray persistence failure elsewhere could make a consumer keyed on
    /// `error != nil` report "channels failed to load" while channels are
    /// healthy. This is set ONLY by `loadChannels()`'s own failure path and
    /// cleared at its entry — consult this, not `error`, for "did channel
    /// loading fail" checks (e.g. CarPlay's root placeholder).
    @Published public var channelLoadError: String?
    /// True once `loadProviders()` has completed at least once. `providers`
    /// starts as an empty array and hydrates asynchronously from Keychain at
    /// launch — before this flips, `providers.isEmpty` is indistinguishable
    /// from "genuinely no accounts configured" (uxa kickback finding 4:
    /// CarPlay's root placeholder read the pre-hydration empty array as
    /// "unconfigured" for a real account, briefly).
    @Published public private(set) var didHydrateProviders = false
    /// Section keys (group names + the Favorites sentinel) the user has
    /// expanded. Empty by default so every section starts collapsed, and
    /// groups appearing later start collapsed too. Session-only, not persisted.
    @Published public var expandedGroups: Set<String> = []
    @Published public private(set) var favoriteOrder: [String] = []
    /// The part of `savedEnabledGroups` that exists in the loaded channels.
    /// Nil means every group is enabled.
    @Published public private(set) var enabledGroups: Set<String>? = nil
    /// The persisted choice, including groups of accounts that are off, failing
    /// or not loaded yet. Change this one; `applyGroupFilter` publishes it.
    private var savedEnabledGroups: Set<String>?
    /// Names in the custom playlists as last seen; nil until they are first loaded.
    private var knownCustomGroups: Set<String>?
    /// Custom groups created since the last save of `savedEnabledGroups`.
    private var newCustomGroups: Set<String> = []
    @Published public private(set) var favoriteGroupOrder: [String] = []
    @Published public private(set) var channelCountByProvider: [UUID: Int] = [:]
    @Published public private(set) var sortedVisibleGroups: [ChannelGroup] = []
    @Published public private(set) var allGroupCounts: [String: Int] = [:]
    /// Provider channels per group: the ones hiding the group hides.
    @Published public private(set) var providerGroupCounts: [String: Int] = [:]
    /// Exact group names from the last complete provider + custom playlist
    /// channel inventory. Set identity preserves case and whitespace.
    @Published public private(set) var availableRawChannelGroupNames: Set<String> = []
    /// Channel counts for the same complete, pre-display-filter inventory.
    @Published public private(set) var availableRawChannelGroupCounts: [String: Int] = [:]
    /// Distinguishes the initial empty inventory from an error-free load.
    @Published public private(set) var hasLoadedCompleteRawChannelGroupInventory = false
    /// A channel load has ended, whatever came of it: failed accounts or locked playlists included, as Android's
    /// `awaitLoaded`. Set before `channels` publishes (beads_mobilemusic-zwct).
    private(set) var didFinishChannelLoad = false
    /// Runtime copy of the persisted exact raw-name selection used for matching.
    @Published public private(set) var selectedSXMGroupNames: Set<String> = []
    @Published public var channelSortOrder: ChannelSortOrder = .providerOrder
    @Published public var groupSortOrder: ChannelSortOrder = .providerOrder
    /// What channel names sort without (parity-efn). Mirrors AppSettings.sortPrefixes.
    public var sortPrefixes: [String] = AppSettings.default.sortPrefixes
    @Published public var channelGroupingMode: ChannelGroupingMode = .allGroups
    /// CarPlay root ordering of Navidrome music vs streaming channel groups
    /// (fnv.9). Mirrors AppSettings.carPlaySourceOrder; CarPlayTemplateManager
    /// observes this to rebuild the root list when it changes.
    @Published public var carPlaySourceOrder: CarPlaySourceOrder = .streamingFirst
    private var rawChannels: [Channel] = []
    private var providerRawChannels: [Channel] = []
    /// Nil means the current provider load is incomplete. The last published
    /// complete inventory remains visible, but custom changes cannot refresh it.
    private var currentCompleteProviderRawGroupCounts: [String: Int]?
    private var channelLoad: Task<Void, Never>?
    private var channelIndex = ChannelIndex()
    private var idRecord = ChannelIDRecord()
    /// What is stored of `idRecord`.
    private var savedIDRecord = ChannelIDRecord()
    /// The first record, in use but not stored until the IDs saved before it can be read.
    private var isIDRecordNew = false
    /// Old saved ID → new one (see `moveSavedIDs`), for the IDs that were stored when they moved. In
    /// memory only: copies read before the move, as CarPlay's, still find their channel after later loads.
    private(set) var movedIDs: [String: String] = [:]
    /// Moves the IDs in the settings; set by `SettingsViewModel`, which owns them. The number moved.
    var moveSettingsChannelIDs: (@MainActor ([String: String]) async -> Int)?
    private var cancellables = Set<AnyCancellable>()

    private let persistence = PersistenceService.shared
    private let settingsFilename: String
    private let customPlaylistManager: CustomPlaylistManager
    private let store: ProviderStore
    /// Reads the settings and the stored accounts at launch; see `canChangeProviders`.
    private var startup: Task<Void, Never>?
    /// Set while `providers` is empty although accounts are stored. Adding one is still
    /// possible if the others are in `undecodableProviders`.
    @Published public private(set) var accountsProblem: StoredAccountsProblem?
    /// parity-373: the account list is gone from iCloud Keychain while this device still has
    /// accounts. Ask whether to keep them here (`keepAccountsGoneFromICloud`) or remove them here
    /// too (`removeAccountsGoneFromICloud`). Dismissing it asks again at the next launch.
    @Published public var accountsGoneFromICloud = false
    /// Stored accounts this version can't decode (a type added by a newer one), as JSON.
    /// A save keeps them as stored; see `AccountList`.
    private var undecodableProviders: [Any] = []
    /// The accounts as this device last read or saved them: a save merges from these.
    private var savedProviders: [Provider] = []
    var hasUnknownAccounts: Bool { !undecodableProviders.isEmpty }
    /// Why a favorite or group was not changed. Separate from `error`, which is about loading.
    @Published var refusedChange: String?
    /// Files of this class that are stored but not in memory. They are never saved over.
    private var unreadable: [String: StoredDataProblem] = [:]
    /// Files of `readOnce` that are in memory.
    private var loaded: Set<String> = []

    /// Test seam: overrides the Subsonic ping logic so unit tests can inject
    /// a mock validator without constructing a real NavidromeAPI.
    /// Production code leaves this nil; ProviderManager then uses NavidromeAPI directly.
    /// Tests set this to a closure that throws on failure or returns on success.
    var subsonicPingValidator: ((URL, String, String) async throws -> Void)?
    /// Test seam: makes the Audiobookshelf sign-in for an account, so tests use no network or Keychain.
    var audiobookshelfAuthMaker: ((Provider) -> AudiobookshelfAuth)?
    /// Test seam for holding a full provider rebuild at a deterministic point.
    var providerChannelLoader: (@MainActor (Provider) async throws -> [Channel])?
    /// Test seam for observing the exact candidates and selection sent to SXM.
    var sxmChannelMatcher: (([Channel], Set<String>) -> Void)?
    /// Test seam: gives the downloads saved before owners to an account (beads_mobilemusic-du1o).
    var giveOwnerlessDownloads: @MainActor (String) -> Void = { DownloadManager.shared.giveOwnerlessDownloads(to: $0) }
    /// Test seam: an Audiobookshelf account was edited, its book places go along (beads_mobilemusic-piby).
    var bookPlacesEdited: (ABSPlaceOwner, ABSPlaceOwner) async -> Void = { await ABSProgressSyncQueue.shared.accountEdited(from: $0, to: $1) }
    /// Test seam: an Audiobookshelf account is about to be saved as signed in as these users, its
    /// downloads' places stay its user's before (beads_mobilemusic-fj7w, -zytt).
    var keepDownloadPlaces: (ABSPlaceOwner, [String]) async throws -> Void = { try await DownloadManager.shared.keepPlaces(of: $0, editedTo: $1) }
    /// Deletes an account's book and episode downloads (beads_mobilemusic-vlhf, Android beads_adagio-295).
    var deleteDownloads: @MainActor (String) -> Void = { DownloadManager.shared.deleteAllForAccount($0) }

    public convenience init() {
        self.init(
            automaticallyLoad: true,
            settingsFilename: Constants.StorageKeys.settings
        )
    }

    convenience init(
        automaticallyLoad: Bool,
        settingsFilename: String = Constants.StorageKeys.settings,
        store: ProviderStore = ProviderStore()
    ) {
        self.init(
            automaticallyLoad: automaticallyLoad,
            settingsFilename: settingsFilename,
            customPlaylistManager: .shared,
            store: store
        )
    }

    init(
        automaticallyLoad: Bool,
        settingsFilename: String = Constants.StorageKeys.settings,
        customPlaylistManager: CustomPlaylistManager,
        store: ProviderStore = ProviderStore()
    ) {
        self.store = store
        self.settingsFilename = settingsFilename
        self.customPlaylistManager = customPlaylistManager
        // Migrate legacy Keychain items to iCloud-syncable attributes
        // BEFORE any keychain read in this init path. Idempotent; see
        // KeychainSyncMigrator and bead 9nl.2. Synchronous so subsequent
        // KeychainService.load calls below (loadProviders) observe the
        // post-migration state.
        KeychainSyncMigrator.runIfNeeded()

        // Re-merge custom playlist channels whenever playlists change
        customPlaylistManager.$playlists
            .dropFirst()
            .sink { [weak self] playlists in
                Task { @MainActor [weak self] in
                    self?.rebuildWithCustomPlaylists(from: playlists)
                }
            }
            .store(in: &cancellables)

        // The accounts can't be read before the first unlock, where CarPlay can start the app.
        NotificationCenter.storedDataMayBeReadable
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in await self?.rereadLockedData() }
            }
            .store(in: &cancellables)

        if automaticallyLoad {
            let startup = Task {
                await loadPersistedSettings()
                await loadProviders()
            }
            self.startup = startup
            Task {
                await startup.value
                if !providers.isEmpty {
                    await loadChannels()
                } else {
                    await loadChannelsWithoutProviders()
                }
            }
        }
    }

    func loadPersistedSettings() async {
        let settings: AppSettings = await read(settingsFilename) ?? .default
        channelSortOrder = settings.channelSortOrder
        groupSortOrder = settings.groupSortOrder
        sortPrefixes = settings.sortPrefixes
        channelGroupingMode = settings.channelGroupingMode
        carPlaySourceOrder = settings.carPlaySourceOrder
        selectedSXMGroupNames = settings.selectedSXMGroupNames
        // Before any channel loads: a toggle made meanwhile must not save over the stored list.
        await loadFavoriteOrder()
        await loadFavoriteGroupOrder()
        savedEnabledGroups = await loadEnabledGroups()
    }

    /// What `file` holds, nil when nothing is stored or when it can't be used, which is noted
    /// in `unreadable`.
    private func read<T: Decodable & Sendable>(_ file: String) async -> T? {
        do {
            let stored: T? = try await persistence.stored(in: file)
            unreadable[file] = await persistence.isDamaged(file) ? .undecodable : nil
            return stored
        } catch {
            if !loaded.contains(file) { unreadable[file] = .locked }
            return nil
        }
    }

    /// Like `read`, but only until `file` could be read once: nil after that, because a change
    /// made during a later read would get lost.
    private func readOnce<T: Decodable & Sendable>(_ file: String, default empty: T) async -> T? {
        guard !loaded.contains(file) else { return nil }
        let stored: T? = await read(file)
        guard unreadable[file] != .locked, loaded.insert(file).inserted else { return nil }
        return stored ?? empty
    }

    /// Call before saving `file`. False, with `refusedChange` set, when that would replace
    /// something that could not be read. Of a damaged file, the save keeps a copy.
    private func canSave(_ file: String, _ what: String) -> Bool {
        guard unreadable[file] == .locked else { return true }
        refusedChange = StoredDataProblem.locked.message(for: what)
        return false
    }

    /// After `resetAfterDeletingAllData`, before the files go: the stopped load, and the saves it started,
    /// are over, so none of them writes a file again (beads_mobilemusic-gyx9).
    func waitForStoppedLoad() async {
        guard !Self.isInChannelLoad else { return } // called from the load itself: it would wait for itself
        await channelLoad?.value
        await customPlaylistManager.waitUntilPersisted()
    }

    @TaskLocal private static var isInChannelLoad = false

    func resetAfterDeletingAllData() {
        channelLoad?.cancel()
        providers = []
        savedProviders = []
        // Else the next save, which reads nothing, would store them again.
        undecodableProviders = []
        favoriteOrder = []
        favoriteGroupOrder = []
        savedEnabledGroups = nil
        // The channel ID record is made again at the next load, as at a first launch.
        loaded = [Constants.StorageKeys.favorites, Constants.StorageKeys.favoriteGroups]
        channelIndex = ChannelIndex()
        idRecord = ChannelIDRecord()
        savedIDRecord = idRecord
        isIDRecordNew = false
        movedIDs = [:]
        ChannelIDRecord.defaults.removeObject(forKey: ChannelIDRecord.ownerKey)
        unreadable = [:]
        refusedChange = nil
    }

    func setSXMGroupSelection(_ groupNames: Set<String>) {
        guard groupNames != selectedSXMGroupNames else { return }
        selectedSXMGroupNames = groupNames
        refreshSXMChannelMatches()
    }

    func refreshSXMChannelMatches() {
        if let sxmChannelMatcher {
            sxmChannelMatcher(rawChannels, selectedSXMGroupNames)
        } else {
            SXMMetadataService.shared.matchChannels(
                rawChannels,
                selectedGroupNames: selectedSXMGroupNames
            )
        }
    }

    public func loadProviders() async {
        defer { didHydrateProviders = true }
        let shownFromCopy = accountsGoneFromICloud  // not the list's: none was deleted elsewhere
        let data: Data?
        do {
            data = try await store.read()
        } catch {
            accountsProblem = .locked
            return
        }
        undecodableProviders = []
        savedProviders = []
        accountsGoneFromICloud = false
        guard let data else {
            // A read that worked and found no list. Only then does this device's copy count.
            let copyData: Data?
            do { copyData = try store.readCopy() } catch {
                // Unreadable like the list itself: never taken for no copy, nor saved over.
                accountsProblem = .locked
                return
            }
            if let copy = copyData.flatMap(AccountList.decode),
               !copy.known.isEmpty || !copy.unknown.isEmpty {
                DebugLogger.shared.log("loadProviders: the account list is gone from iCloud, asking", category: .providers)
                providers = copy.known
                undecodableProviders = copy.unknown
                savedProviders = copy.known
                accountsProblem = copy.known.isEmpty ? .undecodable : nil
                accountsGoneFromICloud = true
                giveOwnerlessDownloadsToTheOnlyABSAccount()
                return
            }
            await loadProvidersFromOldFile()
            return
        }
        let stored = AccountList.decode(data)
        if stored != nil { keepCopy(data) }
        let decoded = stored?.known ?? []
        undecodableProviders = stored?.unknown ?? []
        savedProviders = decoded
        if stored == nil || !undecodableProviders.isEmpty {
            DebugLogger.shared.log(
                "loadProviders: \(decoded.count) accounts read, \(undecodableProviders.count) not understood",
                category: .providers
            )
        }
        // An account deleted on another device: its sign-in here goes too (beads_mobilemusic-9per).
        // Only from a list fully read, else an account not understood would lose its sign-in.
        let deletedElsewhere = stored != nil && undecodableProviders.isEmpty && !shownFromCopy
            ? providers.filter { old in !decoded.contains { $0.id == old.id } } : []
        providers = decoded
        for provider in deletedElsewhere { await auth(toCheck: provider, ssoTokens: nil)?.deleteTokens() }
        accountsProblem = stored == nil || (decoded.isEmpty && !undecodableProviders.isEmpty) ? .undecodable : nil
        giveOwnerlessDownloadsToTheOnlyABSAccount()
    }

    /// Migration: load from plaintext file, move to Keychain, delete file
    private func loadProvidersFromOldFile() async {
        providers = await read(Constants.StorageKeys.providers) ?? []
        accountsProblem = unreadable[Constants.StorageKeys.providers]
        giveOwnerlessDownloadsToTheOnlyABSAccount()
        if !providers.isEmpty, (try? await storeProviders(providers)) != nil {
            await persistence.delete(Constants.StorageKeys.providers)
        }
    }

    /// parity-t68.67: stored accounts no version can read, a list that is not one or a damaged
    /// old file. Never locked ones, which the unlock makes readable, nor a newer version's.
    var offersStartOver: Bool { accountsProblem == .undecodable && undecodableProviders.isEmpty }

    /// Why the stored accounts can't be used, nil when they can.
    var accountsMessage: String? {
        #if os(tvOS) // no start over there, as no Delete All My Data
        accountsProblem?.message(for: "saved accounts")
        #else
        offersStartOver
            ? "Your saved accounts can't be read right now. Restart your phone and try again. "
                + "If this keeps happening, start over with accounts only."
            : accountsProblem?.message(for: "saved accounts")
        #endif
    }

    /// parity-t68.67, only after the user confirms: stored accounts no version can read are set
    /// aside as a copy nothing reads, and the app starts with none. Nothing else changes, and
    /// accounts that can be read by now stay. False, with `error` set and nothing changed, when
    /// they can't be set aside.
    @discardableResult
    func startOverWithAccountsOnly() async -> Bool {
        await startup?.value
        do {
            if let data = try await store.read() {
                // Read again right here: a list synced meanwhile is never set aside.
                if AccountList.decode(data) == nil {
                    try store.setAside()
                    try? store.saveCopy(nil)   // starting over: no question about an older list
                }
            } else if await persistence.isDamaged(Constants.StorageKeys.providers) {
                let url = await persistence.baseDirectoryURL().appendingPathComponent(Constants.StorageKeys.providers)
                try persistence.setAsideFile(at: url)
            }
        } catch {
            DebugLogger.shared.log("startOverWithAccountsOnly: FAILED — \(error.redactedForLog)", category: .providers)
            guard error is KeychainService.PartlySetAside else {
                self.error = "Your saved accounts could not be set aside, so nothing was changed. Try again."
                return false
            }
            await loadProviders()
            self.error = "Some of your saved accounts were set aside, but not all of them. Try again."
            return false
        }
        await loadProviders()
        if accountsProblem == nil { error = nil }
        return true
    }

    private func rereadLockedData() async {
        await startup?.value
        guard accountsProblem != nil || unreadable.values.contains(.locked) else { return }
        KeychainSyncMigrator.runIfNeeded()
        await loadChannels()
        if !unreadable.values.contains(.locked) { refusedChange = nil }
    }

    /// Call before changing `providers`. The launch read replaces the whole list when it ends,
    /// and a change saved before that would replace the stored accounts, so wait for it. False,
    /// with `error` set, while the stored accounts can't be read.
    private func canChangeProviders() async -> Bool {
        await startup?.value
        if accountsProblem != nil { await loadProviders() }
        // Accounts this version doesn't know are written back by every save.
        guard let accountsProblem, undecodableProviders.isEmpty || accountsProblem == .locked else { return true }
        error = accountsMessage
        return false
    }

    /// Validates a candidate provider's credentials/connectivity before it is
    /// persisted.  Subsonic providers are validated via `ping.view` (not
    /// channel count — a fresh library has 0 songs and that's valid). M3U/XC
    /// providers are validated by loading channels and rejecting empty
    /// results.  Sets `self.error` and returns `false` on failure; the caller
    /// is responsible for not persisting the candidate in that case.
    ///
    /// `context` is only used to prefix debug log lines (`"addProvider"` /
    /// `"updateProvider"`) — shared by both call sites (beads_mobilemusic-t96.9).
    /// `auth` is the Audiobookshelf sign-in to check with, from `auth(toCheck:ssoTokens:)`.
    private func validateProvider(_ provider: Provider, auth: AudiobookshelfAuth?, context: String) async -> Bool {
        if case .subsonic(let host, let username, let password) = provider.type {
            // Subsonic: validate connectivity + auth via ping.view.
            // 0 channels is NOT an error for Subsonic (library loading is E2).
            let pingFn = subsonicPingValidator
                ?? { h, u, p in try await NavidromeAPI(host: h, username: u, password: p).ping() }
            do {
                try await pingFn(host, username, password)
                DebugLogger.shared.log(
                    "\(context)[\(provider.name)]: Subsonic ping OK",
                    category: .providers
                )
            } catch {
                self.error = NavidromeAPI.userMessage(for: error, fallback: "Connection failed.")
                DebugLogger.shared.log(
                    "\(context)[\(provider.name)]: REJECTED — Subsonic ping failed: \(error.redactedForLog)",
                    category: .providers
                )
                return false
            }
        } else if let auth {
            // Audiobookshelf: validate connectivity + auth by logging in and
            // listing libraries. 0 books is NOT an error (library loading is a
            // later epic), mirroring the Subsonic ping approach.
            do {
                // OIDC/SSO providers have no password — `auth` already holds their
                // tokens. Skip login() and validate directly.
                if !provider.type.isAudiobookshelfOIDC {
                    _ = try await auth.login()
                }
                let api = AudiobookshelfAPI(host: auth.host, auth: auth)
                _ = try await api.bookLibraries()
                DebugLogger.shared.log(
                    "\(context)[\(provider.name)]: Audiobookshelf login + libraries OK",
                    category: .providers
                )
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DebugLogger.shared.log(
                    "\(context)[\(provider.name)]: REJECTED — Audiobookshelf validation failed: \(error.redactedForLog)",
                    category: .providers
                )
                return false
            }
        } else {
            // M3U / XC: validate by loading channels; reject if empty.
            do {
                let validated = try await loadChannelsWithRetry(from: provider, attempts: 2)
                if validated.isEmpty {
                    error = "\(provider.name): playlist returned no channels"
                    DebugLogger.shared.log(
                        "\(context)[\(provider.name)]: REJECTED — 0 channels from validation",
                        category: .providers
                    )
                    return false
                }
            } catch let validationError {
                error = "\(provider.name): \(validationError.localizedDescription)"
                DebugLogger.shared.log(
                    "\(context)[\(provider.name)]: REJECTED — \(validationError.redactedForLog)",
                    category: .providers
                )
                return false
            }
        }
        return true
    }

    /// The sign-in that checks an Audiobookshelf account before it is saved; nil for other
    /// types. Its tokens are stored only once the check passed, because until then the stored
    /// ones belong to the account being replaced, or to none.
    private func auth(toCheck provider: Provider, ssoTokens: AudiobookshelfAuth.Tokens?) async -> AudiobookshelfAuth? {
        guard case .audiobookshelf(let host, let username, let password) = provider.type else { return nil }
        let auth = audiobookshelfAuthMaker?(provider) ?? AudiobookshelfAuth(
            host: host, username: username, password: password,
            providerID: provider.id.uuidString
        )
        // An SSO account saved without a new sign-in keeps using its stored tokens.
        if ssoTokens != nil || !provider.type.isAudiobookshelfOIDC {
            await auth.startUnsaved(with: ssoTokens)
        }
        return auth
    }

    /// False, with `error` set, when the tokens can't be stored: the account must not be saved.
    private func storeTokens(of auth: AudiobookshelfAuth?) async -> Bool {
        do {
            try await auth?.storeTokens()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// The check failed or was cancelled, so nothing is saved. Cancelling is no error: show
    /// again what the last load said.
    private func checkDidNotPass() -> Bool {
        if Task.isCancelled { error = channelLoadError }
        return false
    }

    /// `ssoTokens` come from an Audiobookshelf SSO sign-in. True once the account is stored,
    /// even if it or another one then doesn't load (as on Android: the form closes and the
    /// Live list shows `error`). False when it isn't stored, with `error` set unless cancelled.
    @discardableResult
    public func addProvider(
        _ provider: Provider, enableAllGroups: Bool = false, ssoTokens: AudiobookshelfAuth.Tokens? = nil
    ) async -> Bool {
        guard await canChangeProviders() else { return false }
        // Pre-validate the candidate provider before touching the persisted
        // provider list.
        error = nil

        let auth = await self.auth(toCheck: provider, ssoTokens: ssoTokens)
        guard await validateProvider(provider, auth: auth, context: "addProvider") else {
            return checkDidNotPass()
        }

        // beads_mobilemusic-uxb.1: re-check right before the mutation, not just
        // at the awaits inside validateProvider — validation can finish and
        // cancellation can land in the same instant, and a caller (e.g.
        // AddProviderView's Cancel/dismiss) must never see a half-added provider.
        guard !Task.isCancelled else { return checkDidNotPass() }

        guard await storeTokens(of: auth) else { return false }
        await retryUnreadableEnabledGroups()
        // Favorites don't count here: they outlive the account they came from.
        let hadAccountGroups = !providerRawChannels.isEmpty
        // Includes groups of accounts that aren't loaded, which must not count as new.
        let knownGroups = Set(rawChannels.map(\.group))
            .union(savedEnabledGroups ?? [])
            .union(favoriteGroupOrder)

        guard await saveProviders(providers + [provider]) else {
            await auth?.undoStoreTokens()
            return false
        }
        await loadChannels()

        // Disable groups that are new from this provider (unless enableAllGroups is set)
        let ownGroups = Set(rawChannels.filter { $0.providerID == provider.id }.map(\.group))
        let newGroups = ownGroups.subtracting(knownGroups)

        if !newGroups.isEmpty {
            if enableAllGroups || (savedEnabledGroups == nil && !hadAccountGroups) {
                // First-time setup, or no account's groups before this one (as on Android):
                // hiding the new ones would hide everything. Keep all groups enabled.
                savedEnabledGroups = nil
                await saveEnabledGroups()
                applyGroupFilter()
            } else {
                // Was "all enabled" (nil) — switch to explicit set excluding new groups.
                // An explicit set doesn't hold them, so it already hides them. knownGroups
                // keeps the groups of an account that failed during the reload above.
                if savedEnabledGroups == nil {
                    savedEnabledGroups = everyGroup(except: newGroups, alsoKnown: knownGroups)
                    await saveEnabledGroups()
                    applyGroupFilter()
                }

                newProviderInfo = NewProviderInfo(
                    providerName: provider.name,
                    groupCount: newGroups.count,
                    channelCount: channelCountByProvider[provider.id] ?? 0
                )
            }
        }
        return true
    }

    /// Saves the account entered in a form; see `addProvider` for the result. The form keeps
    /// one ID for all its tries, so saving it again updates the account instead of adding it twice.
    /// `enableAllGroups` is for first-run setup; same rule as Android's `SetupViewModel`.
    @discardableResult
    func saveNewProvider(
        _ provider: Provider, enableAllGroups: Bool = false, ssoTokens: AudiobookshelfAuth.Tokens? = nil
    ) async -> Bool {
        guard let stored = providers.first(where: { $0.id == provider.id }) else {
            return await addProvider(provider, enableAllGroups: enableAllGroups, ssoTokens: ssoTokens)
        }
        var updated = provider
        updated.isEnabled = stored.isEnabled
        guard await updateProvider(updated, ssoTokens: ssoTokens) else { return false }
        // In setup, another address or login starts with every group on, like the first save.
        if enableAllGroups, stored.type != provider.type { await setAllGroupsEnabled(true) }
        return true
    }

    /// False, with `error` set, when nothing was changed.
    @discardableResult
    public func deleteProvider(_ provider: Provider) async -> Bool {
        guard await canChangeProviders(),
              await saveProviders(providers.filter { $0.id != provider.id }) else { return false }
        await forget([provider])
        return true
    }

    /// What a delete removes besides the account itself: its guide, its downloads and its sign-in,
    /// which is on this device only (beads_mobilemusic-9per).
    private func forget(_ deleted: [Provider]) async {
        for provider in deleted {
            removeEPG(for: provider.id)
            // Its downloads go, finished or not, as on Android: no account would ever use them again. Unsent
            // places stay (`ABSProgressSyncQueue`): only the same user added again takes them.
            deleteDownloads(provider.id.uuidString)
            await auth(toCheck: provider, ssoTokens: nil)?.deleteTokens()
        }
        // parity-9f5: its starred By Source groups ("account — group") go with it, else the export names it.
        await loadFavoriteGroupOrder()
        // Not a name another remaining account still has: its By Source keys are the same.
        let prefixes = deleted.filter { d in !providers.contains { $0.name == d.name } }.map { $0.name + " — " }
        let kept = favoriteGroupOrder.filter { group in !prefixes.contains { group.hasPrefix($0) } }
        if kept != favoriteGroupOrder {
            favoriteGroupOrder = kept
            await saveFavoriteGroupOrder()
        }
        if providers.isEmpty {
            providerRawChannels = []
            rawChannels = []
            channels = []
            allGroupCounts = [:]
            providerGroupCounts = [:]
            error = nil
            await loadChannelsWithoutProviders()
        }
    }

    /// See `addProvider` for the result.
    @discardableResult
    public func updateProvider(_ provider: Provider, ssoTokens: AudiobookshelfAuth.Tokens? = nil) async -> Bool {
        guard await canChangeProviders() else { return false }

        // Pre-validate, same pattern as addProvider: if the updated
        // credentials fail validation, leave the prior good config untouched
        // in providers / on disk.
        error = nil

        let auth = await self.auth(toCheck: provider, ssoTokens: ssoTokens)
        guard await validateProvider(provider, auth: auth, context: "updateProvider") else {
            return checkDidNotPass()
        }

        error = nil

        // beads_mobilemusic-uxb.1: same cancellation re-check as addProvider.
        guard !Task.isCancelled else { return checkDidNotPass() }

        // Whose book places it had: read before the new tokens replace the stored ones.
        let placesWere = await placeOwner(of: providers.first { $0.id == provider.id }, auth: nil)
        let placesAre = await placeOwner(of: provider, auth: auth)
        // Before anything of the edit is stored (Android's `keepDownloadPlaces`): a kill or a failure
        // after it leaves the downloads' places correctly kept, and the next user never opens one at
        // the last user's place.
        if let placesWere {
            do {
                try await keepDownloadPlaces(placesWere, placesAre?.users ?? [])
            } catch {
                DebugLogger.shared.log("updateProvider: download places not kept, nothing saved", category: .providers)
                self.error = "Your accounts could not be saved on this device, so nothing was changed. Try again."
                return false
            }
        }
        guard await storeTokens(of: auth) else { return false }
        // Looked up only now: the list can change during the check.
        guard let index = providers.firstIndex(where: { $0.id == provider.id }) else {
            await auth?.undoStoreTokens()
            error = "This account was deleted, so nothing was changed."
            return false
        }
        let old = providers[index]
        var updated = providers
        updated[index] = provider
        guard await saveProviders(updated) else {
            await auth?.undoStoreTokens()
            return false
        }
        // Changed details mean a different guide: drop the old one, keep it otherwise.
        if old.type != provider.type { removeEPG(for: provider.id) }
        // Its queued book places follow it (Android's `accountEdited` in `updateAccount`).
        if let placesWere, let placesAre {
            await bookPlacesEdited(placesWere, placesAre)
        }
        await loadChannels()
        return true
    }

    /// The user `accountID` is signed in as now, `AudiobookshelfAuth.users().first`: nil when it is
    /// unknown or the account is gone (beads_mobilemusic-zytt).
    func bookUser(ofAccount accountID: String) async -> String? {
        await placeOwner(of: providers.first { $0.id.uuidString == accountID }, auth: nil)?.users.first
    }

    /// The Audiobookshelf accounts, each with whose book places it takes, for `ABSProgressSyncQueue`.
    func bookAccounts() async -> [ABSAccount] {
        var accounts: [ABSAccount] = []
        for provider in providers {
            guard case .audiobookshelf(let host, _, _) = provider.type else { continue }
            accounts.append(ABSAccount(id: provider.id.uuidString, host: host, owner: await placeOwner(of: provider, auth: nil)))
        }
        return accounts
    }

    /// Whose book places `provider` takes, with `auth`, else with its stored sign-in. Nil when it
    /// is no Audiobookshelf account.
    private func placeOwner(of provider: Provider?, auth: AudiobookshelfAuth?) async -> ABSPlaceOwner? {
        guard let provider, case .audiobookshelf(let host, let username, let password) = provider.type else { return nil }
        let auth = auth ?? audiobookshelfAuthMaker?(provider)
            ?? AudiobookshelfAuth(host: host, username: username, password: password, providerID: provider.id.uuidString)
        return await AudiobookshelfAPI(host: host, auth: auth).placeOwner()
    }

    /// False, with `error` set, when nothing was changed.
    @discardableResult
    public func toggleProviderEnabled(_ provider: Provider) async -> Bool {
        guard await canChangeProviders() else { return false }
        guard let index = providers.firstIndex(where: { $0.id == provider.id }) else { return true }
        var updated = providers
        updated[index].isEnabled.toggle()
        guard await saveProviders(updated) else { return false }
        await loadChannels()
        return true
    }

    public var enabledProviderCount: Int {
        providers.filter(\.isEnabled).count
    }

    /// Server-type providers only (Xtream / Navidrome / Audiobookshelf), excluding
    /// M3U. M3U providers are managed exclusively from the Custom M3Us tab, so the
    /// Settings → Accounts lists show only server accounts (beads_mobilemusic-jt8).
    public var serverProviders: [Provider] {
        providers.filter {
            if case .m3u = $0.type { return false }
            return true
        }
    }

    /// Returns a `NavidromeAPI` client for the first enabled Subsonic provider,
    /// or `nil` when none is configured.
    ///
    /// Single-server product scope: when multiple Subsonic providers are
    /// configured, the first enabled one wins.  The browse UI (`MusicLibraryView`)
    /// reads this once on appear; the accessor is cheap (no network I/O).
    public var subsonicAPI: NavidromeAPI? {
        for provider in providers where provider.isEnabled {
            if case .subsonic(let host, let username, let password) = provider.type {
                return NavidromeAPI(host: host, username: username, password: password)
            }
        }
        return nil
    }

    /// Returns an `AudiobookshelfAPI` client for the first enabled ABS provider,
    /// or `nil` when none is configured. Mirrors `subsonicAPI`: single-server
    /// scope, first enabled wins, cheap (no network I/O). The auth actor reuses
    /// the Keychain tokens persisted under the provider id.
    public var audiobookshelfAPI: AudiobookshelfAPI? {
        activeAudiobookshelfProvider.flatMap(Self.audiobookshelfAPI(for:))
    }

    /// The id of `audiobookshelfAPI`'s account, without building the client (no Keychain
    /// read, no session) — cheap enough for a view body (5eth).
    public var audiobookshelfAccountID: String? { activeAudiobookshelfProvider?.id.uuidString }

    private var activeAudiobookshelfProvider: Provider? {
        providers.first {
            guard $0.isEnabled, case .audiobookshelf = $0.type else { return false }
            return true
        }
    }

    /// The client of the ABS account `accountID`, on or off, for a download that
    /// account owns (beads_mobilemusic-pat9); `nil` once that account is gone.
    func audiobookshelfAPI(accountID: String) -> AudiobookshelfAPI? {
        providers.first { $0.id.uuidString == accountID }.flatMap(Self.audiobookshelfAPI(for:))
    }

    static func audiobookshelfAPI(for provider: Provider) -> AudiobookshelfAPI? {
        guard case .audiobookshelf(let host, let username, let password) = provider.type else { return nil }
        let auth = AudiobookshelfAuth(host: host, username: username, password: password, providerID: provider.id.uuidString)
        return AudiobookshelfAPI(host: host, auth: auth)
    }

    /// Merges `changed` into the stored accounts, which another device may have changed, and
    /// makes the result the list in memory. False, with `error` set and nothing stored, when
    /// the stored accounts can't be read or saved, or when an account changed here was deleted
    /// on another device; see `AccountList`.
    private func saveProviders(_ changed: [Provider], keepIfGone: Bool = false) async -> Bool {
        do {
            try await storeProviders(changed, keepIfGone: keepIfGone)
            giveOwnerlessDownloadsToTheOnlyABSAccount()   // the first ABS account may just have come
            return true
        } catch let refused as AccountList.SaveError {
            DebugLogger.shared.log("saveProviders: refused — \(refused)", category: .providers)
            switch refused {
            case .deletedElsewhere:
                await loadProviders()
                error = "This account was deleted, so nothing was changed."
            case .goneFromICloud:
                accountsGoneFromICloud = true
                error = "Your accounts are gone from iCloud, so nothing was changed."
            case .unreadable: error = StoredAccountsProblem.locked.message(for: "saved accounts")
            case .notAList: error = accountsMessage ?? StoredAccountsProblem.undecodable.message(for: "saved accounts")
            }
            return false
        } catch {
            DebugLogger.shared.log("saveProviders: FAILED — \(error.redactedForLog)", category: .providers)
            self.error = "Your accounts could not be saved on this device, so nothing was changed. Try again."
            return false
        }
    }

    /// beads_mobilemusic-du1o: downloads saved before owners go to the only Audiobookshelf account,
    /// on or off; with none or two or more nobody can tell whose they are, so they stay hidden.
    /// Synchronous on the main actor, right after `providers` is set: no account comes or goes
    /// in between. Never fails: a failure is logged and leaves the rows as they were.
    /// An account this build can't read might be a second ABS account, so then nothing is given
    /// (Android reads all accounts or none).
    private func giveOwnerlessDownloadsToTheOnlyABSAccount() {
        let abs = providers.filter { if case .audiobookshelf = $0.type { return true } else { return false } }
        guard abs.count == 1, undecodableProviders.isEmpty else { return }
        giveOwnerlessDownloads(abs[0].id.uuidString)
    }

    private func storeProviders(_ changed: [Provider], keepIfGone: Bool = false) async throws {
        let store = store
        let saved = try await AccountList.save(
            changed, base: savedProviders, unknown: undecodableProviders, keepIfGone: keepIfGone,
            read: store.read, write: { try store.save($0); self.keepCopy($0) }
        )
        accountsGoneFromICloud = false
        providers = saved.known
        undecodableProviders = saved.unknown
        savedProviders = saved.known
        accountsProblem = saved.known.isEmpty && !saved.unknown.isEmpty ? .undecodable : nil
    }

    /// parity-373: the list stored or read is this device's copy now. A failure only means no
    /// question if the list goes later, as before parity-373, so it is logged and ignored.
    private func keepCopy(_ data: Data) {
        guard (try? store.readCopy()) != data else { return }
        do { try store.saveCopy(data) } catch {
            DebugLogger.shared.log("keepCopy: FAILED — \(error.redactedForLog)", category: .providers)
        }
    }

    /// parity-373 Keep: this device's accounts are written back to iCloud. Merged by ID with
    /// whatever is stored by now, so no account is there twice. False, with `error` set, when not saved.
    @discardableResult
    func keepAccountsGoneFromICloud() async -> Bool {
        await startup?.value
        return await saveProviders(providers, keepIfGone: true)
    }

    /// parity-373 Remove: the accounts are removed here too, as a delete of each removes them,
    /// but only on this device: nothing is written to iCloud, where the list is gone already. Their
    /// sign-ins go, as they are on this device only. A list that came back
    /// meanwhile is read instead. False, with `error` set and nothing changed, when it can't be read.
    @discardableResult
    func removeAccountsGoneFromICloud() async -> Bool {
        await startup?.value
        let data: Data?
        do { data = try await store.read() } catch {
            self.error = StoredAccountsProblem.locked.message(for: "saved accounts")
            return false
        }
        guard data == nil else {
            await loadProviders()
            return true
        }
        do { try store.saveCopy(nil) } catch {
            DebugLogger.shared.log("removeAccountsGoneFromICloud: FAILED — \(error.redactedForLog)", category: .providers)
            self.error = "Your accounts could not be removed, so nothing was changed. Try again."
            return false
        }
        let gone = providers
        providers = []
        savedProviders = []
        undecodableProviders = []
        accountsProblem = nil
        accountsGoneFromICloud = false
        await forget(gone)
        return true
    }

    /// The question's message, naming this device ("this iPhone", "this iPad").
    /// Remove deletes their downloads too (`forget`), so it says so, as the delete confirmation does.
    var accountsGoneMessage: String {
        let device = UIDevice.current.model
        return "Keep them on this \(device), or remove them here too? "
            + "If you remove them, their downloaded audiobooks and podcast episodes will also be removed from this \(device)."
    }

    // parity-hma: Android's pattern (AccountManager.kt) — "5204 | ESPN", "5204 - ESPN", ":" and "." too.
    // parity-3c9: a "." is a separator only when no digit follows, so "24.7 News" stays.
    nonisolated private static let streamIDPrefixPattern = try! NSRegularExpression(pattern: #"^\d+\s*(?:[|:\-]|\.(?!\d))+\s*"#)

    public nonisolated static func stripStreamIDPrefix(_ name: String) -> String {
        let range = NSRange(name.startIndex..., in: name)
        guard let match = streamIDPrefixPattern.firstMatch(in: name, range: range),
              let swiftRange = Range(match.range, in: name) else { return name }
        return String(name[swiftRange.upperBound...])
    }

    // MARK: - EPG (beads_mobilemusic-88vt)

    /// Shared bare-id entries: the first provider in `order` with non-empty
    /// entries wins, so the result never depends on download order.
    nonisolated static func mergedEPG(
        _ byProvider: [UUID: [String: [EPGEntry]]],
        order: [UUID]
    ) -> [String: [EPGEntry]] {
        var merged: [String: [EPGEntry]] = [:]
        for id in order {
            let prefix = id.uuidString + ":"
            for (epgID, entries) in byProvider[id] ?? [:] where !entries.isEmpty {
                merged[prefix + epgID] = entries
                if merged[epgID] == nil { merged[epgID] = entries }
            }
        }
        return merged
    }

    /// Replaces (never merges into) one provider's entries. `provider` is the
    /// account as it was when the download started: the result is dropped
    /// unless that account is still in the list, enabled and unedited, so late
    /// downloads (deleted, disabled, edited, or a rejected validation probe)
    /// never land. An empty guide keeps the last good one.
    func setEPG(_ epg: [String: [EPGEntry]], for provider: Provider) {
        guard let current = providers.first(where: { $0.id == provider.id }),
              current.isEnabled, current.type == provider.type else { return }
        if epg.values.allSatisfy(\.isEmpty), epgByProvider[provider.id] != nil { return }
        epgByProvider[provider.id] = epg
        // The fresh full guide supersedes the short guide of any channel it covers.
        for (epgID, entries) in epg where !entries.isEmpty { shortEPGByProvider[provider.id]?[epgID] = nil }
        rebuildEPG()
    }

    /// Stores a channel's short guide under its owning account, with the same
    /// "still enabled and unedited" check as `setEPG`. Empty results are ignored.
    /// See `overlayShortGuides` for who may change the shared bare-id entry.
    func setShortEPG(_ entries: [EPGEntry], epgKey: String, for provider: Provider) {
        guard !entries.isEmpty,
              let current = providers.first(where: { $0.id == provider.id }),
              current.isEnabled, current.type == provider.type else { return }
        shortEPGByProvider[provider.id, default: [:]][epgKey] = entries
        rebuildEPG()
    }

    /// Short guide wins over every overlapping full-guide programme (a changed
    /// start counts as overlap); the rest of the schedule is kept. This is the
    /// single place to change if the PO answers "replace" on spec Q1.
    nonisolated static func mergeShortGuide(_ full: [EPGEntry], with short: [EPGEntry]) -> [EPGEntry] {
        let kept = full.filter { old in !short.contains { $0.start < old.end && old.start < $0.end } }
        return (kept + short).sorted { $0.start < $1.start }
    }

    /// The whole map: `mergedEPG` of the full guides, then short guides on top in two steps:
    /// 1. Shared bare-id entries. Full guides decide the owner: the first account
    ///    in `order` with a full guide for the id. Only the owner's short guide
    ///    updates the entry. With no full guide anywhere, the first account in
    ///    `order` with a short guide creates it. `stream:` keys are never shared.
    /// 2. Each account's own key: its short guide merged over its own full guide,
    ///    or over the shared entry when it has none.
    nonisolated static func overlayShortGuides(
        _ shorts: [UUID: [String: [EPGEntry]]],
        on fullByProvider: [UUID: [String: [EPGEntry]]],
        order: [UUID]
    ) -> [String: [EPGEntry]] {
        var merged = mergedEPG(fullByProvider, order: order)
        for id in order {
            for (epgID, short) in shorts[id] ?? [:] where !epgID.hasPrefix(Channel.streamEPGKeyPrefix) {
                let owner = order.first { fullByProvider[$0]?[epgID]?.isEmpty == false }
                guard owner == id || (owner == nil && merged[epgID] == nil) else { continue }
                merged[epgID] = mergeShortGuide(merged[epgID] ?? [], with: short)
            }
        }
        for id in order {
            for (epgID, short) in shorts[id] ?? [:] {
                let ownKey = "\(id.uuidString):\(epgID)"
                merged[ownKey] = mergeShortGuide(merged[ownKey] ?? merged[epgID] ?? [], with: short)
            }
        }
        return merged
    }

    func removeEPG(for providerID: UUID) {
        epgByProvider[providerID] = nil
        shortEPGByProvider[providerID] = nil
        rebuildEPG()
    }

    /// Drops entries of deleted or disabled providers.
    func pruneEPG() {
        let enabled = Set(providers.filter(\.isEnabled).map(\.id))
        let kept = epgByProvider.filter { enabled.contains($0.key) }
        let keptShort = shortEPGByProvider.filter { enabled.contains($0.key) }
        guard kept.count != epgByProvider.count || keptShort.count != shortEPGByProvider.count else { return }
        epgByProvider = kept
        shortEPGByProvider = keptShort
        rebuildEPG()
    }

    /// Drops ended short-guide programmes first, so they never hide another
    /// listing, then runs again when the next one ends: a channel whose short
    /// guide is over falls back to the other listings without a retune.
    func rebuildEPG() {
        let now = epgNow()
        shortEPGByProvider = shortEPGByProvider.mapValues { guide in
            guide.mapValues { $0.filter { $0.end > now } }.filter { !$0.value.isEmpty }
        }
        epgData = Self.overlayShortGuides(shortEPGByProvider, on: epgByProvider, order: providers.map(\.id))

        shortEPGExpiry?.cancel()
        shortEPGExpiry = nil
        guard let nextEnd = shortEPGByProvider.values.flatMap(\.values).joined().map(\.end).min() else { return }
        let delay = max(nextEnd.timeIntervalSince(now), 1)
        shortEPGExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.rebuildEPG()
        }
    }

    // MARK: - Channel Loading

    /// Reloads every account. Cancelling the caller (a closed form) doesn't stop it, as on
    /// Android: a load cut short leaves no channels. A call during a load waits for it, and
    /// the load runs again when the accounts changed meanwhile. With no accounts left
    /// (Delete All Data) the running load is stopped instead.
    public func loadChannels() async {
        if unreadable[settingsFilename] == .locked || unreadable[Constants.StorageKeys.favoriteGroups] == .locked {
            await loadPersistedSettings()
        }
        if accountsProblem != nil { await loadProviders() }
        if accountsProblem != nil, providers.isEmpty {
            await loadChannelsWithoutProviders()
            return
        }
        if let running = channelLoad {
            DebugLogger.shared.log("loadChannels: already loading — waiting for it", category: .providers)
            if providers.isEmpty { running.cancel() }
            await running.value
            if running.isCancelled { await loadChannels() }
            return
        }
        isLoading = true
        let load = Task {
            await Self.$isInChannelLoad.withValue(true) {
                var enabled: [Provider]
                repeat {
                    enabled = providers.filter(\.isEnabled)
                    await loadChannels(of: enabled)
                } while !Task.isCancelled && enabled != providers.filter(\.isEnabled)
            }
            channelLoad = nil
            isLoading = false
        }
        channelLoad = load
        await load.value
    }

    private func loadChannels(of enabled: [Provider]) async {
        error = nil
        channelLoadError = nil

        pruneEPG()
        await loadIDRecord()
        idRecord.update(with: providers)
        await saveIDRecord() // before an ID with a new scope can be saved
        let m3uCount = enabled.filter { if case .m3u = $0.type { return true } else { return false } }.count
        let xcCount = enabled.filter { if case .xtreamCodes = $0.type { return true } else { return false } }.count
        let subsonicCount = enabled.filter { if case .subsonic = $0.type { return true } else { return false } }.count
        DebugLogger.shared.log(
            "loadChannels: starting — \(enabled.count) enabled providers (\(m3uCount) M3U, \(xcCount) XC, \(subsonicCount) Subsonic)",
            category: .providers
        )

        defer { isRetryingAccounts = false } // stopped or replaced: nobody waits for it
        var results: [AccountLoad] = []
        for provider in enabled {
            DebugLogger.shared.log(
                "loadChannels: loading \(provider.typeLabel) provider \"\(provider.name)\"",
                category: .providers
            )
            guard let prefix = idRecord.idPrefix(of: provider) else {
                // Its channels can't get IDs that are surely its own (beads_mobilemusic-wejo).
                DebugLogger.shared.log("loadChannels: \"\(provider.name)\" skipped, not in the ID record", category: .providers)
                continue
            }
            results.append(await loadAccount(provider, prefix: prefix))
        }
        // An account that failed is tried once more after a pause, one pause for all of them. Meanwhile the others'
        // channels are shown; the retried ones join them in their place (beads_mobilemusic-36v8, as Android #210).
        let retry = results.indices.filter { results[$0].result == nil }
        if !retry.isEmpty {
            if results.contains(where: { $0.result?.channels.isEmpty == false }) {
                isRetryingAccounts = true
                await publishChannels(results, final: false)
            }
            DebugLogger.shared.log("loadChannels: retrying \(retry.count) account(s)", category: .providers)
            try? await Task.sleep(for: channelRetryDelay)
            for i in retry {
                guard !Task.isCancelled else { return }
                results[i] = await loadAccount(results[i].provider, prefix: results[i].prefix)
            }
        }
        await publishChannels(results, final: true)
    }

    private struct AccountLoad {
        let provider: Provider
        let prefix: String
        /// Nil when it failed.
        var result: (sent: [Channel], channels: [Channel])?
        var error: String?
    }

    private func loadAccount(_ provider: Provider, prefix: String) async -> AccountLoad {
        do {
            let sent = try await loadChannelsWithRetry(from: provider, attempts: 1)
            let loaded = await Task.detached(priority: .userInitiated) {
                Self.channels(sent, of: provider, prefix: prefix)
            }.value
            DebugLogger.shared.log(
                "loadChannels: \(provider.typeLabel) \"\(provider.name)\" loaded \(loaded.count) channels",
                category: .providers
            )
            return AccountLoad(provider: provider, prefix: prefix, result: (sent, loaded))
        } catch {
            DebugLogger.shared.log(
                "loadChannels: \(provider.typeLabel) \"\(provider.name)\" FAILED — \(error.redactedForLog)",
                category: .providers
            )
            return AccountLoad(provider: provider, prefix: prefix, error: "\(provider.name): \(error.localizedDescription)")
        }
    }

    /// Publishes the channels of `results` in account order, a failed account's as missing, as one that is off.
    /// Not `final`: before the retry, so errors, saved-ID moves, ESPN matching and "load finished" wait for it.
    private func publishChannels(_ results: [AccountLoad], final: Bool) async {
        let allChannels = results.flatMap { $0.result?.channels ?? [] }
        let loads = results.compactMap { load in load.result.map { (prefix: load.prefix, channels: $0.sent) } }
        let errors = results.compactMap(\.error)
        var counts: [UUID: Int] = [:]
        for load in results { if let loaded = load.result { counts[load.provider.id] = loaded.channels.count } }
        let (index, moved) = await Task.detached(priority: .userInitiated) { [allChannels, loads] in
            (ChannelIndex(allChannels), Self.movedIDs(loads))
        }.value
        // Stopped: the accounts are gone, so publish nothing.
        guard !Task.isCancelled else { return }
        channelCountByProvider = counts
        DebugLogger.shared.log(
            "loadChannels: \(final ? "done" : "before the retry") — \(allChannels.count) channels from \(counts.count)/\(results.count) providers, \(errors.count) failed",
            category: .providers
        )

        if final, !errors.isEmpty {
            self.error = errors.joined(separator: "\n")
            self.channelLoadError = self.error
        }

        // ponytail: not before the retry. An ID without its account moves only when every loaded account agrees,
        // which the missing one may not; a startup station or favourite with an old ID waits for the retry.
        if final { await moveSavedIDs(moved) }
        guard !Task.isCancelled else { return }

        // A complete inventory includes persisted custom playlists, even when
        // their independent startup load finishes after provider hydration.
        // First: a starred copy stars the channel it was copied from.
        await customPlaylistManager.waitUntilHydrated()

        // Restore favorites on full channel set
        await loadFavoriteOrder()
        channelIndex = index
        let sources = copySources(in: customPlaylistManager.playlists)
        let favoriteSet = Set(favoriteOrder.map { favoriteKey($0, sources) })
        providerRawChannels = index.channels.map { channel in
            var c = channel
            c.isFavorite = favoriteSet.contains(c.id)
            return c
        }

        appendCustomPlaylistChannels(from: customPlaylistManager.playlists)
        if final { didFinishChannelLoad = true }
        updateRawChannelGroupInventory(
            providerChannels: providerRawChannels,
            loadSucceeded: errors.isEmpty && customPlaylistManager.problem != .locked
        )

        await reconcileGroupPreferences()
        applyGroupFilter()
        // With the channels, before anyone looks at them: a missing startup station is none from here on.
        if final { isRetryingAccounts = false }

        // Match every raw candidate, including groups hidden from display.
        refreshSXMChannelMatches()

        // Match sports channels to ESPN scoreboard for live scores
        if final { ESPNScoreService.shared.matchChannels(channels) }
    }

    /// `sent` as the app shows it: with the account, and its scope in the channel's ID.
    nonisolated private static func channels(_ sent: [Channel], of provider: Provider, prefix: String) -> [Channel] {
        sent.map { channel in
            Channel(
                id: prefix + channel.id,
                name: provider.stripStreamIDs ? stripStreamIDPrefix(channel.name) : channel.name,
                streamURL: channel.streamURL,
                logoURL: channel.logoURL,
                group: channel.group,
                epgChannelID: channel.epgChannelID,
                isFavorite: channel.isFavorite,
                providerName: provider.name,
                providerID: provider.id
            )
        }
    }

    // MARK: - Login-free M3U IDs (beads_mobilemusic-gyx9, docs/design/channel-id-scheme.md section 3)

    /// Old saved ID → new saved ID, from the accounts that loaded channels: with each account's
    /// prefix, and without one where every loaded channel with that old ID agrees on the new one.
    nonisolated static func movedIDs(_ loads: [(prefix: String, channels: [Channel])]) -> [String: String] {
        var moved: [String: String] = [:]
        var bare: [String: String?] = [:] // nil: the accounts disagree
        for (prefix, channels) in loads {
            for channel in channels {
                guard let old = channel.legacyID else { continue }
                moved[prefix + old] = prefix + channel.id
                if let seen = bare[old] {
                    if seen != channel.id { bare[old] = .some(nil) }
                } else {
                    bare[old] = channel.id
                }
            }
        }
        for case let (old, new?) in bare where moved[old] == nil { moved[old] = new }
        return moved
    }

    /// `ids` with the moved ones replaced, in order. A moved ID already there collapses into its first
    /// occurrence; nothing else is removed.
    nonisolated static func moving(_ ids: [String], _ moved: [String: String]) -> [String] {
        let targets = Set(ids.compactMap { moved[$0] })
        var kept = Set<String>()
        return ids.compactMap { saved in
            let id = moved[saved] ?? saved
            return !targets.contains(id) || kept.insert(id).inserted ? id : nil
        }
    }

    /// Moves every stored ID of an M3U channel without a tvg-id to the login-free one. A pure function of
    /// what is stored and what loaded, so it runs on every load and a second run writes nothing. A store
    /// that can't be read, or fails, keeps its old IDs for a later load; unknown IDs are never dropped.
    private func moveSavedIDs(_ moved: [String: String]) async {
        guard !moved.isEmpty else { return }
        await loadFavoriteOrder()
        await customPlaylistManager.waitUntilHydrated()
        let settings: AppSettings? = await read(settingsFilename)
        var stored = Set(favoriteOrder)
        stored.formUnion(customPlaylistManager.playlists.flatMap(\.groups).flatMap(\.entries).compactMap(\.sourceChannelID))
        stored.formUnion([
            settings?.startupStreamID, settings?.carPlayReconnectSpecificChannel?.channelID,
            UserDefaults.standard.string(forKey: "lastPlayedChannelID"),
        ].compactMap { $0 })
        if case .channel(let id, _)? = LastPlayedItem.load() { stored.insert(id) }
        // ponytail: grows only by IDs stored this session; Delete All empties it.
        movedIDs.merge(moved.filter { stored.contains($0.key) }) { $1 }

        idRecord.moveOlderIDs(moved)
        // First: the stores below are read through it.
        guard await saveIDRecord() else { return }
        var count = 0

        let file = Constants.StorageKeys.favorites
        let favorites = Self.moving(favoriteOrder, moved)
        if favorites != favoriteOrder, loaded.contains(file), unreadable[file] != .locked, !Task.isCancelled {
            count += favoriteOrder.filter { moved[$0] != nil }.count
            favoriteOrder = favorites
            do {
                try await persistence.save(favorites, to: file)
            } catch {
                DebugLogger.shared.log("channel IDs: favourites not stored", category: .providers)
            }
        }

        guard !Task.isCancelled else { return }
        if case .channel(let id, let account)? = LastPlayedItem.load(), let new = moved[id] {
            LastPlayedItem.channel(id: new, providerName: account).save()
            count += 1
        }
        let lastPlayed = "lastPlayedChannelID"
        if let new = UserDefaults.standard.string(forKey: lastPlayed).flatMap({ moved[$0] }) {
            UserDefaults.standard.set(new, forKey: lastPlayed)
            count += 1
        }

        guard !Task.isCancelled else { return }
        count += await customPlaylistManager.moveSourceChannelIDs(moved)
        guard !Task.isCancelled else { return }
        count += await moveSettingsChannelIDs?(moved) ?? 0
        if count > 0 { DebugLogger.shared.log("channel IDs updated: \(count)", category: .providers) }
    }


    // MARK: - Saved Channel IDs (beads_mobilemusic-wejo), see ChannelIDs.swift
    //
    // Versions before this one saved every ID without its account, and older builds still do.

    /// The ID of the channel a saved ID stands for; `id` itself when there is none.
    func channelID(savedAs saved: String) -> String {
        let id = movedIDs[saved] ?? saved
        if channelIndex.contains(id) { return id }
        guard idRecord.olderIDs.contains(id) else { return id }
        return channelIndex.otherAccountsIDs(for: id).first(where: idRecord.mayShowOlderID) ?? id
    }

    func channel(savedAs id: String) -> Channel? {
        let channelID = channelID(savedAs: id)
        return visibleChannels.first { $0.id == channelID }
    }

    /// As `channel(savedAs:)`, in hidden groups too: for the export.
    func loadedChannel(savedAs id: String) -> Channel? {
        let channelID = channelID(savedAs: id)
        return rawChannels.first { $0.id == channelID }
    }

    /// The account whose channels `saved` is the ID of, by its scope: also one that is off or failed (parity-0l4).
    func provider(ofSaved saved: String) -> Provider? {
        let prefix = Channel.scopedID("", in: Channel.scope(ofSaved: saved))
        return providers.first { $0.type.hasChannels && idRecord.idPrefix(of: $0) == prefix }
    }

    /// For data saved with the name of its account. Only an older ID needs the name.
    func channel(savedAs saved: String, account name: String?) -> Channel? {
        let id = movedIDs[saved] ?? saved
        guard idRecord.olderIDs.contains(id) else { return channel(savedAs: id) }
        return visibleChannels.first { $0.sourceID == id && $0.providerName == name && idRecord.mayShowOlderID($0.id) }
    }

    /// Call before saving the ID of a channel the user picked, and don't save it when this
    /// returns false: its scope might not be stored. The ID is then never read as an older one.
    func rememberPicked(_ id: String) async -> Bool {
        if isIDRecordNew { await noteOlderIDs() }
        idRecord.picked(id)
        return await saveIDRecord()
    }

    private func loadIDRecord() async {
        let file = Constants.StorageKeys.channelIDs
        guard !loaded.contains(file) else { return }
        let stored: ChannelIDRecord? = await read(file)
        let owner = ChannelIDRecord.defaults.string(forKey: ChannelIDRecord.ownerKey)
        guard !Task.isCancelled, unreadable[file] != .locked else {
            idRecord = ChannelIDRecord(replacingFor: nil) // for this load only: nothing saved matches
            return
        }
        if let stored {
            idRecord = stored
            savedIDRecord = stored
            isIDRecordNew = false
        } else if unreadable[file] == .undecodable || owner != nil {
            // Damaged (saving keeps a copy), or lost with a restored backup or on a new phone.
            DebugLogger.shared.log("The channel ID record is damaged or missing: a new one is made", category: .providers)
            idRecord = ChannelIDRecord(replacingFor: providers.first { $0.id.uuidString == owner })
            isIDRecordNew = false // an earlier load may have read nothing; saved IDs aren't older ones now
        } else {
            if !isIDRecordNew { idRecord = ChannelIDRecord() }
            isIDRecordNew = true
            await noteOlderIDs()
            return
        }
        loaded.insert(file)
    }

    /// Completes the first record with the IDs saved before it, once all can be read.
    private func noteOlderIDs() async {
        await loadFavoriteOrder()
        let settings: AppSettings? = await read(settingsFilename)
        guard isIDRecordNew, loaded.contains(Constants.StorageKeys.favorites), unreadable[settingsFilename] != .locked else { return }
        var ids = Set(favoriteOrder)
        ids.formUnion([settings?.startupStreamID, settings?.carPlayReconnectSpecificChannel?.channelID].compactMap { $0 })
        if case .channel(let id, _) = LastPlayedItem.load() { ids.insert(id) }
        if let id = UserDefaults.standard.string(forKey: "lastPlayedChannelID") { ids.insert(id) }
        idRecord.noteOlderIDs(ids, accounts: providers)
        isIDRecordNew = false
        loaded.insert(Constants.StorageKeys.channelIDs)
    }

    /// False while the record can't be read or stored; no picked channel is saved then.
    @discardableResult
    private func saveIDRecord() async -> Bool {
        let file = Constants.StorageKeys.channelIDs
        guard loaded.contains(file), unreadable[file] != .locked, !Task.isCancelled else { return false }
        if idRecord != savedIDRecord {
            let record = idRecord
            do {
                try await persistence.save(record, to: file)
                savedIDRecord = record
            } catch {
                DebugLogger.shared.log("The channel ID record could not be stored", category: .providers)
                return false
            }
        }
        ChannelIDRecord.defaults.set(idRecord.owner(in: providers)?.id.uuidString ?? "", forKey: ChannelIDRecord.ownerKey)
        return true
    }

    func loadChannelsWithoutProviders() async {
        if let accountsProblem { error = accountsProblem.message(for: "saved accounts") }
        await customPlaylistManager.waitUntilHydrated()
        await loadFavoriteOrder()
        appendCustomPlaylistChannels(from: customPlaylistManager.playlists)
        // Locked before the first unlock: the accounts' channels load after it, so this is no channel load yet.
        if accountsProblem != .locked { didFinishChannelLoad = true }
        // Accounts that can't be read still have groups: an empty list would not be complete.
        updateRawChannelGroupInventory(
            providerChannels: [],
            loadSucceeded: accountsProblem == nil && customPlaylistManager.problem != .locked
        )
        applyGroupFilter()
        refreshSXMChannelMatches()
    }

    /// Publishes only inventories known to include every enabled provider.
    /// Failed loads retain the last complete inventory rather than exposing a
    /// partial list as settings data.
    func recordRawChannelGroupInventory(from loadedChannels: [Channel], loadSucceeded: Bool) {
        guard loadSucceeded else { return }
        publishRawChannelGroupInventory(Self.rawGroupCounts(for: loadedChannels))
    }

    /// Combines a complete provider result with the currently materialized
    /// custom channels. A provider failure invalidates this refresh baseline
    /// without replacing the last complete published inventory.
    func updateRawChannelGroupInventory(providerChannels: [Channel], loadSucceeded: Bool) {
        guard loadSucceeded else {
            currentCompleteProviderRawGroupCounts = nil
            return
        }

        let providerGroupCounts = Self.rawGroupCounts(for: providerChannels)
        currentCompleteProviderRawGroupCounts = providerGroupCounts
        publishRawChannelGroupInventory(merging: providerGroupCounts, with: customRawChannelGroupCounts)
    }

    private var customRawChannelGroupCounts: [String: Int] {
        Self.rawGroupCounts(for: rawChannels.filter(\.isCustomPlaylist))
    }

    private static func rawGroupCounts(for channels: [Channel]) -> [String: Int] {
        Dictionary(grouping: channels, by: \.group).mapValues(\.count)
    }

    private func publishRawChannelGroupInventory(
        merging providerCounts: [String: Int],
        with customCounts: [String: Int]
    ) {
        var counts = providerCounts
        for (name, count) in customCounts {
            counts[name, default: 0] += count
        }
        publishRawChannelGroupInventory(counts)
    }

    private func publishRawChannelGroupInventory(_ groupCounts: [String: Int]) {
        availableRawChannelGroupCounts = groupCounts
        availableRawChannelGroupNames = Set(groupCounts.keys)
        hasLoadedCompleteRawChannelGroupInventory = true
    }

    /// Wraps `loadChannels(from:)` with a bounded retry. Cold CarPlay
    /// background launches can fail the first network attempt (DNS, TLS
    /// handshake, or transient connectivity), and XC's three sequential
    /// calls magnify that risk. Retries any thrown error once with a
    /// short backoff so a single dropped request doesn't leave the
    /// provider with zero channels until the next manual refresh.
    private func loadChannelsWithRetry(from provider: Provider, attempts: Int) async throws -> [Channel] {
        var lastError: Error?
        for attempt in 1...attempts {
            do {
                if let providerChannelLoader {
                    return try await providerChannelLoader(provider)
                }
                return try await loadChannels(from: provider)
            } catch {
                lastError = error
                if attempt < attempts {
                    DebugLogger.shared.log(
                        "loadChannels[\(provider.name)]: attempt \(attempt)/\(attempts) failed (\(error.redactedForLog)) — retrying",
                        category: .providers
                    )
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
        throw lastError ?? NSError(domain: "ProviderManager", code: -1)
    }

    public func loadChannels(from provider: Provider) async throws -> [Channel] {
        switch provider.type {
        case .m3u(let url, let epgURL):
            DebugLogger.shared.log("M3U[\(provider.name)]: fetching playlist", category: .providers)
            let channels = try await M3UParser.parse(from: url)
            DebugLogger.shared.log(
                "M3U[\(provider.name)]: parsed \(channels.count) channels",
                category: .providers
            )
            if let epgURL {
                do {
                    let epg = try await EPGParser.parse(from: epgURL)
                    await MainActor.run { self.setEPG(epg, for: provider) }
                } catch {
                    // Not an account error, as for Xtream below and on Android: the account
                    // forms stay open while `error` is set.
                    DebugLogger.shared.log(
                        "M3U[\(provider.name)]: guide unavailable — \(error.localizedDescription)",
                        category: .providers
                    )
                }
            }
            return channels

        case .xtreamCodes(let host, let username, let password):
            var api = XtreamCodesAPI(host: host, username: username, password: password)
            DebugLogger.shared.log("XC[\(provider.name)]: authenticate", category: .providers)
            let authResponse = try await api.authenticate()
            api.applyAuthFormats(authResponse)
            DebugLogger.shared.log("XC[\(provider.name)]: getLiveCategories", category: .providers)
            let categories = try await api.getLiveCategories()
            DebugLogger.shared.log("XC[\(provider.name)]: getLiveStreams", category: .providers)
            let streams = try await api.getLiveStreams()
            DebugLogger.shared.log(
                "XC[\(provider.name)]: fetched \(streams.count) streams across \(categories.count) categories",
                category: .providers
            )

            // Load EPG in background — non-fatal, mirrors M3U behavior
            if let xmltvURL = api.xmltvURL {
                Task {
                    do {
                        let epg = try await EPGParser.parse(from: xmltvURL)
                        await MainActor.run { self.setEPG(epg, for: provider) }
                    } catch {
                        // EPG failure is non-fatal
                    }
                }
            }

            return api.convertToChannels(streams: streams, categories: categories)

        case .subsonic:
            // TODO(E2): load Navidrome library separately from the channels pipeline.
            // Subsonic contributes no channels to the live pipeline in E1; library
            // loading (artists, albums, songs) is deferred to E2. Returning [] is
            // correct — it is NOT an error, and the 0-channels guard in addProvider/
            // updateProvider is intentionally bypassed for Subsonic providers.
            return []

        case .audiobookshelf:
            // Audiobookshelf contributes no live channels — same as Subsonic.
            // Library (audiobooks/chapters) loading is a later epic. Returning []
            // is correct and the 0-channels guard is bypassed for ABS in
            // validateProvider above.
            return []
        }
    }

    // MARK: - Custom Playlist Integration

    private func appendCustomPlaylistChannels(from playlists: [CustomPlaylist]) {
        let sources = copySources(in: playlists)
        let favoriteSet = Set(favoriteOrder.map { favoriteKey($0, sources) })
        // One entry in two playlists shows once per playlist, as on Android (beads_mobilemusic-wu6z).
        let providerIDs = Set(providerRawChannels.map(\.id))
        var customChannels: [Channel] = []

        for playlist in playlists {
            for group in playlist.groups {
                for entry in group.entries {
                    let channel = entry.asChannel(groupName: group.name, playlistName: playlist.name)
                    guard !providerIDs.contains(channel.id) else { continue }
                    var c = channel
                    c.isFavorite = favoriteSet.contains(sources[c.id] ?? c.id)
                    customChannels.append(c)
                }
            }
        }

        rawChannels = providerRawChannels + customChannels

        // Compute all group counts (including disabled groups) for management UI
        let grouped = Dictionary(grouping: rawChannels, by: \.group)
        allGroupCounts = grouped.mapValues(\.count)
        providerGroupCounts = Dictionary(grouping: providerRawChannels, by: \.group).mapValues(\.count)

        // Show groups the user just created. The first list seen is the stored one:
        // a group hidden there stays hidden. Playlists that can't be read yet don't count.
        if customPlaylistManager.problem == nil {
            let names = Set(playlists.flatMap(\.groups).map(\.name))
            if let known = knownCustomGroups {
                newCustomGroups.formUnion(names.subtracting(known).subtracting(providerGroupCounts.keys))
            }
            knownCustomGroups = names
        }
        savedEnabledGroups?.formUnion(newCustomGroups)
    }

    func rebuildWithCustomPlaylists(from playlists: [CustomPlaylist]) {
        appendCustomPlaylistChannels(from: playlists)
        if let providerGroupCounts = currentCompleteProviderRawGroupCounts {
            publishRawChannelGroupInventory(merging: providerGroupCounts, with: customRawChannelGroupCounts)
        }
        applyGroupFilter()
        refreshSXMChannelMatches()
        if savedEnabledGroups != nil, !newCustomGroups.isEmpty { Task { await saveEnabledGroups() } }
    }

    // MARK: - Favorites

    /// Patches `isFavorite` across all three parallel channel arrays
    /// (`channels` / `rawChannels` / `providerRawChannels`) for one channel ID.
    /// Does not touch `favoriteOrder` — callers handle that themselves since
    /// each call site's ordering semantics differ (beads_mobilemusic-t96.10).
    /// Also every channel that is the same favourite (`favoriteKey`): a copy and its channel.
    private func setFavorite(_ isFavorite: Bool, forChannelID channelID: String) {
        let sources = copySources(in: customPlaylistManager.playlists)
        let key = sources[channelID] ?? channelID
        for id in [key] + sources.filter({ $0.value == key }).map(\.key) {
            setFavorite(isFavorite, forOneChannelID: id)
        }
    }

    private func setFavorite(_ isFavorite: Bool, forOneChannelID id: String) {
        // Every copy: one entry can be in two playlists (beads_mobilemusic-wu6z).
        for index in channels.indices where channels[index].id == id {
            channels[index].isFavorite = isFavorite
        }
        for index in rawChannels.indices where rawChannels[index].id == id {
            rawChannels[index].isFavorite = isFavorite
        }
        if let provIndex = providerRawChannels.firstIndex(where: { $0.id == id }) {
            providerRawChannels[provIndex].isFavorite = isFavorite
        }
    }

    /// False, with `refusedChange` set, while the stored favorites can't be read.
    private func canChangeFavorites() async -> Bool {
        await loadFavoriteOrder()
        return canSave(Constants.StorageKeys.favorites, "favorites")
    }

    public func toggleFavorite(_ channel: Channel) async {
        // The intent is what the user saw, not what a re-read of the file may hold.
        guard let shown = channels.first(where: { $0.id == channel.id }) else { return }
        let newValue = !shown.isFavorite
        guard await canChangeFavorites() else { return }
        let sources = copySources(in: customPlaylistManager.playlists)
        let key = sources[channel.id] ?? channel.id
        // A copy's star is its channel's, as on Android, also while that channel isn't loaded.
        if newValue, !(await rememberPicked(key)) {
            if canSave(Constants.StorageKeys.channelIDs, "favorites") {
                refusedChange = "Your favorites could not be saved on this device, so nothing was changed. Try again."
            }
            return
        }

        setFavorite(newValue, forChannelID: channel.id)

        if newValue {
            if !favoriteOrder.contains(where: { favoriteKey($0, sources) == key }) { favoriteOrder.append(key) }
        } else {
            // Every ID of the favourite goes (its row's, and one of an account that is gone), or the
            // row comes back; a copy with the same address but another key stays, as on Android.
            let row = favoriteRows().first { $0.ids.contains { favoriteKey($0, sources) == key } }?.ids ?? []
            let ids = Set(row + favoriteOrder.filter { favoriteKey($0, sources) == key })
            for id in ids { setFavorite(false, forChannelID: channelID(savedAs: id)) }
            favoriteOrder.removeAll(where: ids.contains)
        }
        await saveFavoriteOrder()
        rebuildVisibleGroups()
    }

    public var favoriteChannels: [Channel] { favoriteRows().map(\.channel) }

    /// Displayed Favorites rows. `ids` holds every loaded `favoriteOrder` ID that is the
    /// row's favourite (`favoriteKey`), in `favoriteOrder` order. As on Android's
    /// FavoritesViewModel, rows merge only by that key: a custom-playlist copy that knows
    /// the channel it was copied from goes with that channel (beads_mobilemusic-srbr, bj26);
    /// copies with the same stream URL are each their own row (beads_mobilemusic-m51g).
    private func favoriteRows() -> [(channel: Channel, ids: [String])] {
        let channelMap = Dictionary(channels.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let sources = copySources(in: customPlaylistManager.playlists)
        let copies = Dictionary(sources.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        // `key`: what the row's channel is a favourite of, as Android's favoriteKey: a copy's
        // channel, else the channel itself. Account channels take priority over copies.
        var rows: [(channel: Channel, ids: [String], key: String)] = []
        for id in favoriteOrder {
            // As on Android: a copy shows as its channel; a starred channel that isn't shown, such as
            // of a deleted account, as its copy.
            let saved = channelID(savedAs: id)
            guard let channel = channelMap[sources[saved] ?? saved] ?? channelMap[saved] ?? copies[saved].flatMap({ channelMap[$0] })
            else { continue }
            let source = channel.isCustomPlaylist ? sources[channel.id] : nil
            let key = source ?? channel.id
            // ponytail: linear scan, Favorites lists are short
            if let idx = rows.firstIndex(where: { $0.key == key }) {
                rows[idx].ids.append(id)
                if rows[idx].channel.isCustomPlaylist && !channel.isCustomPlaylist {
                    rows[idx].channel = channel
                }
            } else {
                rows.append((channel, [id], key))
            }
        }
        return rows.map { ($0.channel, $0.ids) }
    }

    /// Playlist copy ID → the channel it was copied from, for copies that recorded it.
    private func copySources(in playlists: [CustomPlaylist]) -> [String: String] {
        Dictionary(
            playlists.flatMap(\.groups).flatMap(\.entries).compactMap { entry in
                entry.sourceChannelID.map { (entry.id.uuidString, channelID(savedAs: $0)) }
            }, uniquingKeysWith: { first, _ in first })
    }

    /// What a saved favourite is a favourite of, as Android's favoriteKey (beads_mobilemusic-bj26):
    /// a playlist copy's channel, so the two are one star; else the channel itself.
    private func favoriteKey(_ saved: String, _ sources: [String: String]) -> String {
        let id = channelID(savedAs: saved)
        return sources[id] ?? id
    }

    public func clearFavorites() async {
        guard await canChangeFavorites() else { return }
        for id in favoriteOrder {
            setFavorite(false, forChannelID: channelID(savedAs: id))
        }
        favoriteOrder = []
        await saveFavoriteOrder()
        rebuildVisibleGroups()
    }

    /// `source`/`destination` are offsets into the visible `favoriteChannels`
    /// (as SwiftUI `onMove` reports them), not into `favoriteOrder`.
    public func moveFavorite(from source: IndexSet, to destination: Int) {
        let newOrder = Self.reorderedFavoriteOrder(
            favoriteOrder, groups: favoriteRows().map(\.ids),
            from: source, to: destination
        )
        guard newOrder != favoriteOrder else { return }
        favoriteOrder = newOrder
        Task { await saveFavoriteOrder() }
    }

    /// Applies a move expressed in visible-row offsets to the full persisted
    /// order. `groups[i]` is every `order` ID shown as row i (duplicates by stream
    /// URL collapse into one row). Slots held by any grouped ID are refilled with
    /// the groups in their new order; IDs in no group (unloaded provider) keep
    /// their slots.
    nonisolated static func reorderedFavoriteOrder(
        _ order: [String], groups: [[String]],
        from source: IndexSet, to destination: Int
    ) -> [String] {
        var moved = groups
        moved.move(fromOffsets: source, toOffset: destination)
        let grouped = Set(groups.joined())
        var next = moved.joined().makeIterator()
        return order.map { grouped.contains($0) ? (next.next() ?? $0) : $0 }
    }

    public func removeFavorite(at offsets: IndexSet) {
        // Map offsets through the rows to every saved ID each row stands for
        let rows = favoriteRows()
        let idsToRemove = offsets.filter(rows.indices.contains).flatMap { rows[$0].ids }
        for id in idsToRemove {
            favoriteOrder.removeAll { $0 == id }
        }
        for id in idsToRemove {
            setFavorite(false, forChannelID: channelID(savedAs: id))
        }
        rebuildVisibleGroups()
        Task { await saveFavoriteOrder() }
    }

    private func loadFavoriteOrder() async {
        guard let stored = await readOnce(Constants.StorageKeys.favorites, default: [String]()) else { return }
        favoriteOrder = stored
        guard !channels.isEmpty else { return }
        for id in stored { setFavorite(true, forChannelID: channelID(savedAs: id)) }
        rebuildVisibleGroups()
    }

    private func saveFavoriteOrder() async {
        guard loaded.contains(Constants.StorageKeys.favorites), canSave(Constants.StorageKeys.favorites, "favorites") else { return }
        do {
            try await persistence.save(favoriteOrder, to: Constants.StorageKeys.favorites)
        } catch {
            self.error = "Failed to save favorites: \(error.localizedDescription)"
        }
    }

    // MARK: - Group Filtering & Favorites

    public var visibleChannels: [Channel] { channels }

    private func applyGroupFilter() {
        let present = savedEnabledGroups?.intersection(allGroupCounts.keys)
        if enabledGroups != present { enabledGroups = present }
        if let enabled = enabledGroups {
            // Hiding hides only the provider's channels, never the user's own (parity-t68.49, as on Android).
            channels = rawChannels.filter { $0.isCustomPlaylist || enabled.contains($0.group) }
        } else {
            channels = rawChannels
        }
        rebuildVisibleGroups()
    }

    public func rebuildVisibleGroups() {
        let groupKeyPath: KeyPath<Channel, String>
        switch channelGroupingMode {
        case .allGroups:
            groupKeyPath = \.group
        case .byProvider:
            groupKeyPath = \.providerGroupKey
        case .bySource:
            groupKeyPath = \.sourceGroupKey
        }
        let grouped = Dictionary(grouping: channels, by: { $0[keyPath: groupKeyPath] })
        let order = groupOrder(for: channels, by: groupKeyPath)

        sortedVisibleGroups = grouped.map { name, chans in
            ChannelGroup(name: name, channels: sortedChannels(chans), isFavorite: favoriteGroupOrder.contains(name))
        }
        .sorted { order($0.name, $1.name) }
    }

    /// `channels` in `channelSortOrder`, names compared without `sortPrefixes` (parity-efn). Each name is
    /// stripped once, not on every compare: lists run to 10k+ channels.
    func sortedChannels(_ channels: [Channel]) -> [Channel] {
        let compare: (String, String) -> ComparisonResult
        switch channelSortOrder {
        case .providerOrder: return channels
        case .natural: compare = { $0.localizedStandardCompare($1) }
        case .alphabetical: compare = { $0.localizedCaseInsensitiveCompare($1) }
        }
        let prefixes = sortPrefixes
        return channels.map { ($0, $0.name.sortName(strippingPrefixes: prefixes)) }
            .sorted { compare($0.1, $1.1) == .orderedAscending }
            .map(\.0)
    }

    /// Group order of the channel list, the Guide and CarPlay: favourites first, then `groupSortOrder`.
    /// As on Android, a hidden group shown for its custom channels goes after every other group,
    /// favourite or not, in playlist order.
    func groupOrder(for channels: [Channel], by key: KeyPath<Channel, String> = \.group) -> (String, String) -> Bool {
        let hidden = key == \Channel.group ? enabledGroups.map { Set(providerGroupCounts.keys).subtracting($0) } ?? [] : []
        let favOrder = favoriteGroupOrder
        let grpSort = groupSortOrder
        // Build first-seen index for provider order of groups
        var groupFirstIndex: [String: Int] = [:]
        for (index, channel) in channels.enumerated() where groupFirstIndex[channel[keyPath: key]] == nil {
            groupFirstIndex[channel[keyPath: key]] = index
        }
        return { a, b in
            switch (hidden.contains(a), hidden.contains(b)) {
            case (true, true): return (groupFirstIndex[a] ?? Int.max) < (groupFirstIndex[b] ?? Int.max)
            case (true, false): return false
            case (false, true): return true
            case (false, false): break
            }
            let aFav = favOrder.firstIndex(of: a)
            let bFav = favOrder.firstIndex(of: b)
            switch (aFav, bFav) {
            case let (.some(ai), .some(bi)): return ai < bi
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none):
                switch grpSort {
                case .providerOrder:
                    return (groupFirstIndex[a] ?? Int.max) < (groupFirstIndex[b] ?? Int.max)
                case .natural:
                    return a.localizedStandardCompare(b) == .orderedAscending
                case .alphabetical:
                    return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
                }
            }
        }
    }

    /// False for a group with only custom channels: hiding never hides the user's own channels.
    public func canHideGroup(_ group: String) -> Bool {
        providerGroupCounts[group] != nil
    }

    /// Hide Group in the channel list's menu: only for real groups whose provider channels are
    /// shown. A hidden group's custom part has no Hide, as on Android: it would show the group again.
    public func offersHideGroup(_ group: String) -> Bool {
        channelGroupingMode == .allGroups && canHideGroup(group) && isGroupEnabled(group)
    }

    public func isGroupEnabled(_ group: String) -> Bool {
        guard let enabled = enabledGroups else { return true }
        return enabled.contains(group)
    }

    public func toggleGroupEnabled(_ group: String) async {
        // The intent is what the user saw, not what a re-read of the file may hold.
        let enable = !isGroupEnabled(group)
        guard await canChangeEnabledGroups() else { return }
        if savedEnabledGroups != nil {
            if enable {
                savedEnabledGroups?.insert(group)
                savedEnabledGroups?.remove(Self.hiddenMarker + group)
            } else {
                savedEnabledGroups?.remove(group)
                if savedEnabledGroups?.contains(where: { $0.hasPrefix(Self.allShownMarker) }) == true {
                    savedEnabledGroups?.insert(Self.hiddenMarker + group)
                }
            }
            collapseEnabledGroupsIfAll()
        } else if !enable {
            // First disable: transition from nil (all enabled) to explicit set minus this group
            savedEnabledGroups = everyGroup(except: [group])
        }
        await saveEnabledGroups(userHidGroups: !enable)
        applyGroupFilter()
    }

    public func setAllGroupsEnabled(_ enabled: Bool) async {
        guard await canChangeEnabledGroups() else { return }
        savedEnabledGroups = enabled ? nil : []
        await saveEnabledGroups(userHidGroups: !enabled)
        applyGroupFilter()
    }

    public func isGroupFavorite(_ group: String) -> Bool {
        favoriteGroupOrder.contains(group)
    }

    public func toggleGroupFavorite(_ group: String) async {
        let add = !isGroupFavorite(group) // what the user saw, as in `toggleFavorite`
        await loadFavoriteGroupOrder()
        guard canSave(Constants.StorageKeys.favoriteGroups, "favorite groups") else { return }
        favoriteGroupOrder.removeAll { $0 == group && !add }
        if add, !favoriteGroupOrder.contains(group) { favoriteGroupOrder.append(group) }
        await saveFavoriteGroupOrder()
        rebuildVisibleGroups()
    }

    /// `source`/`destination` are offsets into the favorite groups on screen, which
    /// leave out groups of accounts that aren't loaded; those keep their slots.
    public func moveGroupFavorite(from source: IndexSet, to destination: Int) {
        let visible = favoriteGroupOrder.filter { allGroupCounts[$0] != nil }
        favoriteGroupOrder = Self.reorderedFavoriteOrder(
            favoriteGroupOrder, groups: visible.map { [$0] },
            from: source, to: destination
        )
        rebuildVisibleGroups()
        Task { await saveFavoriteGroupOrder() }
    }

    /// Reloads the stored group choices. Never prunes them: a group missing here
    /// may belong to an account that is off, failing or not loaded yet, and only
    /// the user removes a favorite.
    private func reconcileGroupPreferences() async {
        await loadFavoriteGroupOrder()
        savedEnabledGroups = await loadEnabledGroups()
        let returned = showGroupsOfReturnedAccounts()
        let collapsed = collapseEnabledGroupsIfAll()
        if returned || collapsed || (savedEnabledGroups != nil && !newCustomGroups.isEmpty) {
            await saveEnabledGroups()
        } else if !enabledGroupsFileUnreadable {
            newCustomGroups = [] // every group is shown: nothing to store
        }
    }

    // "All enabled" also covers the groups of an account that isn't loaded, whose names are
    // not known. When it turns into a list of names, the list gets an entry for each such
    // account, and the hidden names, until the account is back. The NUL keeps both apart from
    // real group names; older builds read them as groups that don't exist.
    nonisolated private static let allShownMarker = "\u{0}all-shown:" // + account ID
    nonisolated private static let hiddenMarker = "\u{0}hidden:" // + group name

    /// "All enabled" without `hidden`, as a list for `savedEnabledGroups`.
    private func everyGroup(except hidden: Set<String>, alsoKnown: Set<String> = []) -> Set<String> {
        let groups = Set(allGroupCounts.keys).union(favoriteGroupOrder).union(alsoKnown).subtracting(hidden)
        let missing = missingChannelAccounts.map { Self.allShownMarker + $0.id.uuidString }
        guard !missing.isEmpty else { return groups }
        return groups.union(missing).union(hidden.map { Self.hiddenMarker + $0 })
    }

    /// Accounts from `everyGroup` that are loaded now: their groups become part of the list,
    /// except the names the user hid. False when there are none.
    private func showGroupsOfReturnedAccounts() -> Bool {
        guard var saved = savedEnabledGroups else { return false }
        let missing = Set(missingChannelAccounts.map(\.id))
        let returned = providers.map(\.id).filter {
            !missing.contains($0) && saved.remove(Self.allShownMarker + $0.uuidString) != nil
        }
        guard !returned.isEmpty else { return false }
        for channel in providerRawChannels where channel.providerID.map(returned.contains) == true {
            if !saved.contains(Self.hiddenMarker + channel.group) { saved.insert(channel.group) }
        }
        if !saved.contains(where: { $0.hasPrefix(Self.allShownMarker) }) {
            saved = saved.filter { !$0.hasPrefix(Self.hiddenMarker) }
        }
        savedEnabledGroups = saved
        return true
    }

    /// Back to nil ("all enabled", which also covers groups added later) once
    /// every group is on. Only when every account is loaded: otherwise a hidden
    /// group may just be missing, and would come back visible.
    @discardableResult
    private func collapseEnabledGroupsIfAll() -> Bool {
        let groups = Set(providerGroupCounts.keys) // the only groups that can be hidden
        guard let saved = savedEnabledGroups, !groups.isEmpty, saved.isSuperset(of: groups),
              areAllChannelAccountsLoaded else { return false }
        savedEnabledGroups = nil
        return true
    }

    private var areAllChannelAccountsLoaded: Bool {
        currentCompleteProviderRawGroupCounts != nil && missingChannelAccounts.isEmpty
    }

    /// Accounts with channels that are off, failing or not loaded yet.
    private var missingChannelAccounts: [Provider] {
        providers.filter { $0.type.hasChannels && channelCountByProvider[$0.id, default: 0] == 0 }
    }

    /// Stored instead of an empty list when the user hides every group. An empty list
    /// can't say that: older builds wrote it by mistake. They read this as a group that
    /// doesn't exist. The NUL keeps it apart from real group names.
    nonisolated static let allGroupsHiddenMarker = "\u{0}all-groups-hidden"

    /// Set when the stored hidden-groups file exists but could not be read. The file is
    /// then left alone, so that a launch with the data not yet readable can't cost the
    /// user their choices.
    private var enabledGroupsFileUnreadable: Bool { unreadable[Constants.StorageKeys.enabledGroups] != nil }

    /// Before the user changes a group.
    private func canChangeEnabledGroups() async -> Bool {
        await startup?.value // until then nothing seems to be hidden
        await retryUnreadableEnabledGroups()
        let file = Constants.StorageKeys.enabledGroups
        if unreadable[file] == .undecodable { unreadable[file] = nil }
        return canSave(file, "hidden groups")
    }

    /// Before a change is applied on top of the saved choice: if the file could not
    /// be read earlier, try once more. When it now reads, the change builds on its
    /// content; otherwise the flag and the in-memory state stay as they were.
    private func retryUnreadableEnabledGroups() async {
        guard enabledGroupsFileUnreadable else { return }
        let loaded = await loadEnabledGroups()
        if !enabledGroupsFileUnreadable { savedEnabledGroups = loaded }
    }

    /// Only the user can hide every group (Disable All, or hiding the last one). Any
    /// other save of an empty set is skipped, so it can't store the marker.
    private func saveEnabledGroups(userHidGroups: Bool = false) async {
        guard !enabledGroupsFileUnreadable else { return }
        if savedEnabledGroups?.isEmpty == true, !userHidGroups { return }
        newCustomGroups = []
        do {
            if let enabled = savedEnabledGroups {
                let stored = enabled.isEmpty ? [Self.allGroupsHiddenMarker] : Array(enabled)
                try await persistence.save(stored, to: Constants.StorageKeys.enabledGroups)
            } else {
                await persistence.delete(Constants.StorageKeys.enabledGroups)
            }
        } catch {
            self.error = "Failed to save group preferences: \(error.localizedDescription)"
        }
    }

    private func loadEnabledGroups() async -> Set<String>? {
        // Nil shows every group until the file can be read or the user changes one.
        let stored: [String]? = await read(Constants.StorageKeys.enabledGroups)
        guard let arr = stored else { return nil }
        // Not a choice the user made (see allGroupsHiddenMarker): drop it (all enabled).
        guard !arr.isEmpty else {
            await persistence.delete(Constants.StorageKeys.enabledGroups)
            return nil
        }
        return Set(arr).subtracting([Self.allGroupsHiddenMarker]).union(newCustomGroups)
    }

    private func saveFavoriteGroupOrder() async {
        guard loaded.contains(Constants.StorageKeys.favoriteGroups), canSave(Constants.StorageKeys.favoriteGroups, "favorite groups") else { return }
        do {
            try await persistence.save(favoriteGroupOrder, to: Constants.StorageKeys.favoriteGroups)
        } catch {
            self.error = "Failed to save group favorites: \(error.localizedDescription)"
        }
    }

    private func loadFavoriteGroupOrder() async {
        if let stored = await readOnce(Constants.StorageKeys.favoriteGroups, default: [String]()) { favoriteGroupOrder = stored }
    }
}

private extension Provider {
    /// For the load log.
    var typeLabel: String {
        switch type {
        case .m3u: return "M3U"
        case .xtreamCodes: return "XC"
        case .subsonic: return "Subsonic"
        case .audiobookshelf: return "Audiobookshelf"
        }
    }
}
