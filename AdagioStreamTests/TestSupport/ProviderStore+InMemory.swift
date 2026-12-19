import Foundation
@testable import AdagioStream

extension ProviderStore {
    /// For tests that change accounts: the simulator's Keychain on CI refuses every save,
    /// and an account that can't be stored is not added.
    @MainActor
    static func inMemory() -> ProviderStore {
        var stored: Data?
        return ProviderStore(read: { stored }, save: { stored = $0 })
    }
}
