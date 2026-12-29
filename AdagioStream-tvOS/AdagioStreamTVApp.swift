import SwiftUI

@main
struct AdagioStreamTVApp: App {
    @StateObject private var audioPlayer = AudioPlayerService.shared
    @StateObject private var providerManager = ProviderManager.shared
    @StateObject private var settingsViewModel = SettingsViewModel(audioPlayer: AudioPlayerService.shared)

    init() {
        HTTPDiskCache.install()
        Task { @MainActor in ShortEPGLoader.shared.start() }
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(audioPlayer)
                .environmentObject(providerManager)
                .environmentObject(settingsViewModel)
                // parity-373: the account list is gone from iCloud Keychain, this device still has it.
                .alert("Your accounts are gone from iCloud", isPresented: $providerManager.accountsGoneFromICloud) {
                    Button("Keep") { Task { await providerManager.keepAccountsGoneFromICloud() } }
                    Button("Remove", role: .destructive) { Task { await providerManager.removeAccountsGoneFromICloud() } }
                } message: {
                    Text(providerManager.accountsGoneMessage)
                }
        }
    }
}
