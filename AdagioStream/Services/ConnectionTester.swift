import Foundation

/// The single connection test behind every Navidrome / Audiobookshelf form
/// (Settings add/edit and first-run setup). Parity-t68.11.
///
/// Security contract: a test never reads, writes or clears the Keychain and
/// never touches a saved account. Audiobookshelf sign-in is built with
/// in-memory token closures, so the real account's tokens cannot be changed
/// by success, failure or cancel. Nothing here logs the server, username,
/// password or token.
enum ConnectionTester {

    enum Target { case navidrome, audiobookshelf }

    /// The button is enabled only with a usable server URL, username and password.
    static func canTest(host: String, username: String, password: String) -> Bool {
        ProviderFormValidation.isValidURL(
            host.trimmingCharacters(in: .whitespacesAndNewlines),
            allowedSchemes: ProviderFormValidation.allowedURLSchemes
        ) && !username.isEmpty && !password.isEmpty
    }

    /// Same checks Save runs (Navidrome ping; Audiobookshelf sign-in + libraries),
    /// so the two never describe one problem in two ways. Throws on failure.
    ///
    /// The token closures default to in-memory no-ops, never the Keychain. The
    /// parameters exist only so tests can observe that they, not the Keychain,
    /// were used. `providerID` is a throwaway: it only names a token slot that
    /// no real account shares.
    static func test(
        _ target: Target,
        host: URL,
        username: String,
        password: String,
        session: URLSession? = nil,
        providerID: String = UUID().uuidString,
        loadTokens: @escaping (String) -> AudiobookshelfAuth.Tokens? = { _ in nil },
        saveTokens: @escaping (AudiobookshelfAuth.Tokens, String) -> Void = { _, _ in },
        clearTokens: @escaping (String) -> Void = { _ in }
    ) async throws {
        switch target {
        case .navidrome:
            try await NavidromeAPI(host: host, username: username, password: password, session: session).ping()
        case .audiobookshelf:
            let auth = AudiobookshelfAuth(
                host: host, username: username, password: password, providerID: providerID,
                session: session,
                loadTokens: loadTokens, saveTokens: saveTokens, clearTokens: clearTokens
            )
            _ = try await auth.login()
            _ = try await AudiobookshelfAPI(host: host, auth: auth).bookLibraries()
        }
    }

    /// The text shown for a failure: the same message Save shows.
    static func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

/// State of one form's test. At most one test runs; changing a tested field
/// calls `reset()`, which cancels it. A generation counter makes sure a result
/// from an older test can never show, even if its work ignores cancellation.
@MainActor
final class ConnectionTestModel: ObservableObject {

    enum State: Equatable {
        case idle
        case testing
        case success
        case failure(String)
    }

    @Published private(set) var state = State.idle
    private var task: Task<Void, Never>?
    private var generation = 0

    var isTesting: Bool { state == .testing }

    /// Starts a test unless one is already running (double tap = one request).
    func start(_ work: @escaping () async throws -> Void) {
        guard !isTesting else { return }
        generation += 1
        let mine = generation
        state = .testing
        task = Task { [weak self] in
            let result: State
            do {
                try await work()
                result = .success
            } catch {
                result = .failure(ConnectionTester.message(for: error))
            }
            guard let self, self.generation == mine, !Task.isCancelled else { return }
            self.state = result
            self.task = nil
        }
    }

    /// Back to idle; cancels a running test and discards its eventual result.
    func reset() {
        generation += 1
        task?.cancel()
        task = nil
        if state != .idle { state = .idle }
    }
}
