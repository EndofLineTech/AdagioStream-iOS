import Combine
import Foundation
import SwiftUI
import UIKit

@MainActor
public final class SettingsViewModel: ObservableObject {
    typealias SettingsSaver = @MainActor (AppSettings, String) async throws -> Void

    @Published public var settings: AppSettings
    @Published public var settingsError: String?
    private static let notSaved = "Your settings could not be saved on this device, so nothing was changed. Try again."
    /// Why a setting was not changed.
    @Published var refusedChange: String?
    @Published private(set) var isSXMSelectionPersistenceInFlight = false

    private let persistence = PersistenceService.shared
    private let audioPlayer: AudioPlayerService
    private let providerManager: ProviderManager
    private let settingsFilename: String
    var settingsSaver: SettingsSaver
    private(set) var hasLoadedSettings = false
    private var loading: Task<Void, Never>?
    /// What `settings` goes back to when a change can't be saved.
    private var savedSettings = AppSettings.default
    /// Settings that can't be read don't mean a first start.
    var needsSetup: Bool { hasLoadedSettings && !settings.hasCompletedSetup }
    /// The stored settings could not be read, so they must not be replaced.
    private var isLocked = false
    private var cancellables = Set<AnyCancellable>()
    private var settingsPersistenceTail: Task<Void, Never>?

    public convenience init(audioPlayer: AudioPlayerService) {
        self.init(
            audioPlayer: audioPlayer,
            providerManager: .shared,
            settingsFilename: Constants.StorageKeys.settings,
            automaticallyLoad: true
        )
    }

    init(
        audioPlayer: AudioPlayerService,
        providerManager: ProviderManager,
        settingsFilename: String,
        automaticallyLoad: Bool,
        settingsSaver: SettingsSaver? = nil
    ) {
        self.audioPlayer = audioPlayer
        self.providerManager = providerManager
        self.settingsFilename = settingsFilename
        self.settings = AppSettings.default
        self.settingsError = nil
        self.settingsSaver = settingsSaver ?? { settings, filename in
            try await PersistenceService.shared.save(settings, to: filename)
        }
        audioPlayer.settingsViewModel = self
        providerManager.moveSettingsChannelIDs = { [weak self] in await self?.moveChannelIDs($0) ?? 0 }
        providerManager.$availableRawChannelGroupNames
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.migrateSXMGroupSelectionIfNeeded()
                }
            }
            .store(in: &cancellables)
        NotificationCenter.storedDataMayBeReadable
            .sink { [weak self] _ in
                Task { @MainActor in if self?.isLocked == true { await self?.loadSettings() } }
            }
            .store(in: &cancellables)
        if automaticallyLoad {
            _ = startLoading()
        }
    }

    /// Does nothing once the settings are loaded: what was changed since must not be replaced.
    public func loadSettings() async {
        guard !hasLoadedSettings else { return }
        await startLoading().value
    }

    private func startLoading() -> Task<Void, Never> {
        if let loading { return loading }
        let task = Task {
            await readSettings()
            loading = nil
        }
        loading = task
        return task
    }

    private func readSettings() async {
        var loadedSettings = AppSettings.default
        do {
            if let stored: AppSettings = try await persistence.stored(in: settingsFilename) { loadedSettings = stored }
        } catch {
            isLocked = true
            return
        }
        guard !hasLoadedSettings else { return } // Delete All My Data
        if isLocked {
            isLocked = false
            refusedChange = nil
        }
        var migrationNote: String?
        let range = Constants.bufferDurationRange
        let clamped = min(max(loadedSettings.bufferDuration, range.lowerBound), range.upperBound)
        if clamped != loadedSettings.bufferDuration {
            migrationNote = "clamped \(Int(loadedSettings.bufferDuration))s -> \(Int(clamped))s"
            loadedSettings.bufferDuration = clamped
        }
        // One-time bump: 2s was the original default and proved too tight for
        // cellular driving (skipping, cutouts).  Settings saved before this ran
        // and still at exactly 2.0 are almost certainly on the old default.
        // The flag keeps a 2s chosen afterwards (beads_mobilemusic-k2c8).
        if !loadedSettings.hasCompletedBufferDefaultMigration {
            loadedSettings.hasCompletedBufferDefaultMigration = true
            if loadedSettings.bufferDuration == Constants.legacyDefaultBufferDuration {
                loadedSettings.bufferDuration = Constants.defaultBufferDuration
                migrationNote = "migrated legacy default \(Int(Constants.legacyDefaultBufferDuration))s -> \(Int(Constants.defaultBufferDuration))s"
            } else {
                migrationNote = migrationNote ?? "buffer default migration done"
            }
        }
        if let migrated = LegacySXMGroupSelectionMigration.migrate(
            settings: loadedSettings,
            availableGroupNames: providerManager.availableRawChannelGroupNames,
            inventoryIsComplete: providerManager.hasLoadedCompleteRawChannelGroupInventory
        ) {
            if let persisted = await persistSXMSettings({ migrated }) {
                loadedSettings = persisted
                migrationNote = migrationNote ?? "initialized explicit SiriusXM groups from legacy matching"
            }
        } else if migrationNote != nil {
            let settingsToSave = loadedSettings
            await performOrderedSettingsPersistence {
                try? await self.settingsSaver(settingsToSave, self.settingsFilename)
            }
        }
        settings = loadedSettings
        savedSettings = loadedSettings
        providerManager.setSXMGroupSelection(settings.selectedSXMGroupNames)
        hasLoadedSettings = true
        let source = migrationNote ?? "loaded from persisted settings"
        DebugLogger.shared.log("Settings loaded: bufferDuration=\(Int(settings.bufferDuration))s (\(source))", category: .player)
        audioPlayer.updateBufferDuration(settings.bufferDuration)
        audioPlayer.artworkDisplayMode = settings.artworkDisplayMode
        audioPlayer.applyQueuePreferences(
            repeatMode: settings.repeatMode,
            shuffleEnabled: settings.shuffleEnabled
        )
        DebugLogger.shared.isEnabled = settings.debugLoggingEnabled
        ESPNScoreService.shared.setLivePollInterval(settings.espnLivePollInterval.interval)
        logSettingsSnapshot()
    }

    /// Dumps a redacted snapshot of all user-facing settings + environment to
    /// the debug log.  Used when triaging logs uploaded by users: gives us
    /// what knobs are set without leaking provider URLs, credentials, or
    /// individually identifying stream IDs.
    private func logSettingsSnapshot() {
        let log = DebugLogger.shared
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let device = UIDevice.current
        let providers = ProviderManager.shared.providers
        let providerSummary: String
        if providers.isEmpty {
            providerSummary = "0 (or still loading)"
        } else {
            var xtreamCount = 0
            var m3uCount = 0
            var subsonicCount = 0
            var absCount = 0
            var enabledCount = 0
            for provider in providers {
                if provider.isEnabled { enabledCount += 1 }
                switch provider.type {
                case .xtreamCodes: xtreamCount += 1
                case .m3u: m3uCount += 1
                case .subsonic: subsonicCount += 1
                case .audiobookshelf: absCount += 1
                }
            }
            providerSummary = "total=\(providers.count), enabled=\(enabledCount), xtreamCodes=\(xtreamCount), m3u=\(m3uCount), subsonic=\(subsonicCount), audiobookshelf=\(absCount)"
        }
        let channels = ProviderManager.shared.channels.count
        let snapshot = """
        ===== SETTINGS SNAPSHOT =====
        Build: v\(version) (\(build))
        OS: iOS \(device.systemVersion) on \(deviceModelIdentifier()) (\(device.model))
        Locale: \(Locale.current.identifier)
        --- Playback ---
        bufferDuration: \(Int(settings.bufferDuration))s
        artworkDisplayMode: \(settings.artworkDisplayMode)
        startupStreamID: \(settings.startupStreamID == nil ? "unset" : "set (redacted)")
        carPlayReconnectResume: \(settings.carPlayReconnectResume.rawValue)
        --- Display ---
        appearanceMode: \(settings.appearanceMode)
        textSizeMode: \(settings.textSizeMode)
        channelGroupingMode: \(settings.channelGroupingMode)
        channelSortOrder: \(settings.channelSortOrder)
        groupSortOrder: \(settings.groupSortOrder)
        sortPrefixes: \(settings.sortPrefixes)
        --- Services ---
        espnLivePollInterval: \(settings.espnLivePollInterval.label)
        debugLoggingEnabled: \(settings.debugLoggingEnabled)
        hasCompletedSetup: \(settings.hasCompletedSetup)
        --- Data ---
        providers: \(providerSummary)
        channels: \(channels)
        --- Network ---
        path: \(audioPlayer.networkPathSummary)
        ============================
        """
        for line in snapshot.split(separator: "\n", omittingEmptySubsequences: false) {
            log.log(String(line), category: .general)
        }
    }

    private func deviceModelIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        let identifier = mirror.children.reduce("") { partial, element in
            guard let value = element.value as? Int8, value != 0 else { return partial }
            return partial + String(UnicodeScalar(UInt8(value)))
        }
        return identifier.isEmpty ? "unknown" : identifier
    }

    /// Waits for a read that is running: a change saved before its end would replace what is
    /// stored. False while the stored settings can't be read. Tries once more.
    private func canChangeSettings() async -> Bool {
        await loading?.value
        if isLocked { await loadSettings() }
        if isLocked { settings = .default } // a control may have changed it already
        return !isLocked
    }

    /// Makes one change and stores it. False, with `refusedChange` set, when nothing was changed.
    @discardableResult
    func change(_ edit: (inout AppSettings) -> Void) async -> Bool {
        guard await canChangeSettings() else {
            refusedChange = StoredDataProblem.locked.message(for: "settings")
            return false
        }
        edit(&settings)
        return await saveSettings()
    }

    /// Stores `settings`. False, with `refusedChange` set, when nothing was changed. Prefer
    /// `change`: what was changed before the stored settings could be read is lost here.
    @discardableResult
    public func saveSettings() async -> Bool {
        let wasUnread = isLocked || loading != nil
        guard await canChangeSettings() else {
            refusedChange = StoredDataProblem.locked.message(for: "settings")
            return false
        }
        let isSaved = wasUnread ? false : await performOrderedSettingsPersistence {
            let settingsToSave = self.settings
            do {
                try await self.settingsSaver(settingsToSave, self.settingsFilename)
                self.savedSettings = settingsToSave
                return true
            } catch {
                // A newer change is saved next.
                if self.settings == settingsToSave { self.settings = self.savedSettings }
                return false
            }
        }
        if !isSaved {
            refusedChange = Self.notSaved
        }
        audioPlayer.updateBufferDuration(settings.bufferDuration)
        return isSaved
    }

    func migrateSXMGroupSelectionIfNeeded() async {
        guard hasLoadedSettings,
              let migrated = LegacySXMGroupSelectionMigration.migrate(
                  settings: settings,
                  availableGroupNames: providerManager.availableRawChannelGroupNames,
                  inventoryIsComplete: providerManager.hasLoadedCompleteRawChannelGroupInventory
              ) else { return }

        guard let persisted = await persistSXMSettings({ migrated }) else { return }
        providerManager.setSXMGroupSelection(persisted.selectedSXMGroupNames)
    }

    public func updateBufferDuration(_ duration: TimeInterval) async {
        await change { $0.bufferDuration = duration }
    }

    public func updateAppearance(_ mode: AppearanceMode) async {
        await change { $0.appearanceMode = mode }
    }

    public func updateTextSize(_ mode: TextSizeMode) async {
        await change { $0.textSizeMode = mode }
    }

    public func updateStartupStream(_ channelID: String?) async {
        guard await canSave(picked: channelID) else { return }
        await change { $0.startupStreamID = channelID }
    }

    public func updateChannelSortOrder(_ order: ChannelSortOrder, providerManager: ProviderManager) async {
        guard await change({ $0.channelSortOrder = order }) else { return }
        providerManager.channelSortOrder = order
        providerManager.rebuildVisibleGroups()
    }

    public func updateSortPrefixes(_ prefixes: [String], providerManager: ProviderManager) async {
        guard await change({ $0.sortPrefixes = prefixes }) else { return }
        providerManager.sortPrefixes = prefixes
        providerManager.rebuildVisibleGroups()
    }

    public func updateGroupSortOrder(_ order: ChannelSortOrder, providerManager: ProviderManager) async {
        guard await change({ $0.groupSortOrder = order }) else { return }
        providerManager.groupSortOrder = order
        providerManager.rebuildVisibleGroups()
    }

    public func updateChannelGroupingMode(_ mode: ChannelGroupingMode, providerManager: ProviderManager) async {
        guard await change({ $0.channelGroupingMode = mode }) else { return }
        providerManager.channelGroupingMode = mode
        providerManager.rebuildVisibleGroups()
    }

    /// fnv.9: CarPlay-only ordering of Navidrome music vs streaming channel
    /// groups. Does not affect the in-app channel list, so no rebuild is
    /// needed — CarPlayTemplateManager observes providerManager.carPlaySourceOrder.
    public func updateCarPlaySourceOrder(_ order: CarPlaySourceOrder, providerManager: ProviderManager) async {
        guard await change({ $0.carPlaySourceOrder = order }) else { return }
        providerManager.carPlaySourceOrder = order
    }

    public func updateArtworkDisplayMode(_ mode: ArtworkDisplayMode) async {
        guard await change({ $0.artworkDisplayMode = mode }) else { return }
        audioPlayer.artworkDisplayMode = mode
        audioPlayer.refreshNowPlayingInfo()
    }

    public func completeSetup() async {
        await change { $0.hasCompletedSetup = true }
    }

    public func markTabReorgTipSeen() async {
        await change { $0.hasSeenTabReorgTip = true }
    }

    public func updateESPNLivePollInterval(_ interval: ESPNLivePollInterval) async {
        guard await change({ $0.espnLivePollInterval = interval }) else { return }
        ESPNScoreService.shared.setLivePollInterval(interval.interval)
    }

    @discardableResult
    public func updateSXMGroupSelection(_ groupNames: Set<String>) async -> Bool {
        guard await canChangeSettings() else {
            settingsError = StoredDataProblem.locked.message(for: "settings")
            return false
        }
        guard await persistSXMSettings({
            var candidate = self.settings
            candidate.selectedSXMGroupNames = groupNames
            candidate.hasCompletedSXMGroupSelectionMigration = true
            return candidate
        }) != nil else { return false }
        providerManager.setSXMGroupSelection(groupNames)
        return true
    }

    func waitUntilPersisted() async {
        await settingsPersistenceTail?.value
    }

    func resetAfterDeletingAllData() {
        settings = .default
        savedSettings = .default
        settingsError = nil
        refusedChange = nil
        isLocked = false
        hasLoadedSettings = true
    }

    private func persistSXMSettings(
        _ candidateProvider: @escaping @MainActor () -> AppSettings
    ) async -> AppSettings? {
        guard !isSXMSelectionPersistenceInFlight else { return nil }
        isSXMSelectionPersistenceInFlight = true
        defer { isSXMSelectionPersistenceInFlight = false }

        return await performOrderedSettingsPersistence {
            let candidate = candidateProvider()
            do {
                try await self.settingsSaver(candidate, self.settingsFilename)
                self.settings.selectedSXMGroupNames = candidate.selectedSXMGroupNames
                self.settings.hasCompletedSXMGroupSelectionMigration =
                    candidate.hasCompletedSXMGroupSelectionMigration
                self.savedSettings = candidate
                self.settingsError = nil
                return candidate
            } catch {
                self.settingsError = "Failed to save settings: \(error.localizedDescription)"
                return nil
            }
        }
    }

    private func performOrderedSettingsPersistence<Result>(
        _ operation: @escaping @MainActor () async -> Result
    ) async -> Result {
        await withCheckedContinuation { continuation in
            let predecessor = settingsPersistenceTail
            settingsPersistenceTail = Task { @MainActor in
                await predecessor?.value
                continuation.resume(returning: await operation())
            }
        }
    }

    public func updateDebugLogging(_ enabled: Bool) async {
        guard await change({ $0.debugLoggingEnabled = enabled }) else { return }
        DebugLogger.shared.isEnabled = enabled
        if enabled {
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
            let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
            DebugLogger.shared.log("Debug logging ENABLED by user — v\(version) build \(build)", category: .general)
        }
    }

    /// Toggles offline mode (l31.3).  When on, the Music tab restricts to
    /// downloaded tracks only and suppresses network browse/search calls.
    public func updateSaveAudioWhenPaused(_ enabled: Bool) async {
        await change { $0.saveAudioWhenPaused = enabled }
    }

    public func updateOfflineMode(_ enabled: Bool) async {
        await change { $0.offlineMode = enabled }
    }

    /// Podcast episode sort order (E3 / c2s.4). Drives both episode list
    /// display order and whole-show auto-play direction — views read
    /// `settings.podcastEpisodeSortOrder.podcastEpisodeOrder` directly, no
    /// AudioPlayerService push needed (unlike bufferDuration/artwork mode).
    public func updatePodcastEpisodeSortOrder(_ order: PodcastEpisodeSortOrder) async {
        await change { $0.podcastEpisodeSortOrder = order }
    }

    /// What to auto-play when a podcast episode ends (beads_mobilemusic-5aj.2).
    /// Read directly off `settings.podcastEpisodeEndBehavior` by
    /// `AudioPlayerService` at the moment an episode ends — no push needed.
    public func updatePodcastEpisodeEndBehavior(_ behavior: PodcastEpisodeEndBehavior) async {
        await change { $0.podcastEpisodeEndBehavior = behavior }
    }

    /// Auto-delete a downloaded episode once it's marked finished (E4 / 6b5.4).
    /// Default OFF; audiobooks are never affected (checked only on the
    /// episode-ended path — see `AudioPlayerService.audiobookFileEnded`).
    public func updateAutoDeleteEpisodeAfterPlayed(_ enabled: Bool) async {
        await change { $0.autoDeleteEpisodeAfterPlayed = enabled }
    }

    /// CarPlay-reconnect resume behavior (beads_mobilemusic-cpr). Off by
    /// default; changing this does NOT touch `handleRouteChange` — the
    /// resume logic lives entirely in `CarPlayTemplateManager`, gated on
    /// this setting, so route-change behavior is unaffected regardless of
    /// value here.
    public func updateCarPlayReconnectResume(_ mode: CarPlayReconnectResume) async {
        await change { $0.carPlayReconnectResume = mode }
    }

    /// The "Specific station" CarPlay-resume target. `nil` clears it (e.g.
    /// when the user switches the mode away from `.specific`).
    public func updateCarPlayReconnectSpecificChannel(_ channel: CarPlayResumeChannel?) async {
        guard await canSave(picked: channel?.channelID) else { return }
        await change { $0.carPlayReconnectSpecificChannel = channel }
    }

    /// The startup stream and the CarPlay station move with their channel's ID (beads_mobilemusic-gyx9).
    /// Silent: settings not read, or a failed save, keep the old IDs for a later load. The number moved.
    func moveChannelIDs(_ moved: [String: String]) async -> Int {
        await loading?.value
        guard hasLoadedSettings, !isLocked else { return 0 }
        func move(_ settings: inout AppSettings) -> Int {
            var count = 0
            if let new = settings.startupStreamID.flatMap({ moved[$0] }) {
                settings.startupStreamID = new
                count += 1
            }
            if let new = settings.carPlayReconnectSpecificChannel.flatMap({ moved[$0.channelID] }) {
                settings.carPlayReconnectSpecificChannel?.channelID = new
                count += 1
            }
            return count
        }
        var probe = settings
        guard move(&probe) > 0 else { return 0 }
        return await performOrderedSettingsPersistence {
            var candidate = self.settings
            let count = move(&candidate)
            guard count > 0 else { return 0 }
            do {
                try await self.settingsSaver(candidate, self.settingsFilename)
            } catch {
                return 0
            }
            _ = move(&self.settings)
            _ = move(&self.savedSettings)
            return count
        }
    }

    /// See `ProviderManager.rememberPicked`. False with `refusedChange` set.
    private func canSave(picked channelID: String?) async -> Bool {
        guard let channelID, !(await providerManager.rememberPicked(channelID)) else { return true }
        refusedChange = Self.notSaved
        return false
    }
}

/// One-time bridge from the historical runtime group matcher to explicit raw
/// group identities.
enum LegacySXMGroupSelectionMigration {
    private static let legacyGroupPattern = #"(?i)\b(siriusxm|sirius\s*xm|sxm|sirius|xm)\b"#

    static func migrate(
        settings: AppSettings,
        availableGroupNames: Set<String>,
        inventoryIsComplete: Bool
    ) -> AppSettings? {
        guard !settings.hasCompletedSXMGroupSelectionMigration,
              inventoryIsComplete else { return nil }

        var migrated = settings
        migrated.selectedSXMGroupNames = Set(availableGroupNames.filter {
            $0.range(of: legacyGroupPattern, options: .regularExpression) != nil
        })
        migrated.hasCompletedSXMGroupSelectionMigration = true
        return migrated
    }
}
