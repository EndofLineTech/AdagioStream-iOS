import Foundation

/// Blocking HTTP reader for the capture thread: one response at a time, read as
/// it arrives. `cancel()` and `dropCurrent()` may be called from any thread.
///
/// `@unchecked Sendable`: every mutable field is guarded by `condition`.
final class HTTPStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Response {
        /// After redirects.
        let url: URL
        let status: Int
        let mimeType: String?
        /// nil when the server doesn't say, as live servers don't.
        let length: Int64?
        let icyInterval: Int?
    }

    enum Failure: Error, CustomStringConvertible {
        case stalled
        case dropped
        case status(Int)
        /// Network trouble; URLError code.
        case network(Int)
        /// TLS or a malformed response: libVLC may still cope with this server.
        case unusable(String)

        /// Safe to log: holds no URL.
        var description: String {
            switch self {
            case .stalled: return "no data"
            case .dropped: return "network changed"
            case .status(let code): return "HTTP \(code)"
            case .network(let code): return "error \(code)"
            case .unusable(let reason): return reason
            }
        }
    }

    private let condition = NSCondition()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var response: Response?
    private var chunks: [Data] = []
    private var isDone = false
    private var failure: Failure?
    private var redirects = 0
    private var cancelled = false
    private var invalidated = false

    var isCancelled: Bool { condition.withLock { cancelled } }

    static func isHTTP(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased()) }

    // MARK: Capture thread

    /// Replaces the current response. Returns once the status line is in.
    func open(_ url: URL, timeout: TimeInterval) throws -> Response {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3600)  // ours are stricter
        // What libVLC sends for this app.
        request.setValue("AdagioStream/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("1", forHTTPHeaderField: "Icy-MetaData")
        // libVLC sends user:pass@ without waiting to be asked.
        if let user = url.user(percentEncoded: false), !user.isEmpty {
            let credentials = Data("\(user):\(url.password(percentEncoded: false) ?? "")".utf8).base64EncodedString()
            request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
        }
        condition.lock()
        defer { condition.unlock() }
        task?.cancel()
        if cancelled { throw Failure.dropped }
        response = nil
        chunks = []
        isDone = false
        failure = nil
        redirects = 0
        let session = session ?? makeSession()
        self.session = session
        task = session.dataTask(with: request)
        task?.resume()
        try wait(timeout) { response != nil }
        // A refused redirect still brings its 302, maybe before we woke up.
        if let failure, case .unusable = failure { throw failure }
        guard let response else { throw Failure.unusable("no response") }
        return response
    }

    /// The next bytes, or nil at the end of the body.
    func read(timeout: TimeInterval) throws -> Data? {
        condition.lock()
        defer { condition.unlock() }
        try wait(timeout) { !chunks.isEmpty }
        defer { chunks = [] }
        return chunks.isEmpty ? nil : chunks.reduce(into: Data()) { $0.append($1) }
    }

    func sleep(_ seconds: TimeInterval) {
        condition.withLock {
            let deadline = Date().addingTimeInterval(seconds)
            while !cancelled, condition.wait(until: deadline) {}
        }
    }

    /// Returns once the connection is gone (bounded).
    func close() {
        condition.lock()
        defer { condition.unlock() }
        guard let session else { return }
        session.invalidateAndCancel()
        let deadline = Date().addingTimeInterval(2)
        while !invalidated, condition.wait(until: deadline) {}
        self.session = nil
    }

    /// Holds the lock. Returns when `ready`, or when the response is over.
    private func wait(_ timeout: TimeInterval, until ready: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !ready() {
            if cancelled { throw Failure.dropped }
            if let failure { throw failure }
            if isDone { return }
            if !condition.wait(until: deadline), !ready(), !isDone, failure == nil {
                task?.cancel()
                throw Failure.stalled
            }
        }
    }

    // MARK: Any thread

    func cancel() {
        condition.withLock {
            cancelled = true
            session?.invalidateAndCancel()
            condition.broadcast()
        }
    }

    func dropCurrent() {
        condition.withLock {
            guard !isDone else { return }
            failure = .dropped
            task?.cancel()
            condition.broadcast()
        }
    }

    // MARK: URLSession

    private func makeSession() -> URLSession {
        // Ephemeral: cookies last as long as this station, across redirects and
        // HLS requests, and nothing is written to disk.
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForResource = 7 * 24 * 3600
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let follow = condition.withLock { () -> Bool in
            guard task === self.task else { return false }
            redirects += 1
            if redirects > Constants.TimeShift.maxRedirects {
                fail(.unusable("too many redirects"))
                return false
            }
            guard let url = request.url, Self.isHTTP(url) else {
                fail(.unusable("redirect to another protocol"))
                return false
            }
            return true
        }
        completionHandler(follow ? request : nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPDigest else {
            return completionHandler(.performDefaultHandling, nil)
        }
        condition.withLock { if task === self.task { fail(.unusable("digest authentication")) } }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        condition.withLock {
            guard dataTask === task, let url = response.url else { return }
            self.response = Response(
                url: url, status: http?.statusCode ?? 200, mimeType: response.mimeType,
                length: response.expectedContentLength >= 0 ? response.expectedContentLength : nil,
                icyInterval: http?.value(forHTTPHeaderField: "icy-metaint").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) })
            condition.broadcast()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.withLock {
            guard dataTask === task, failure == nil else { return }
            chunks.append(data)
            condition.broadcast()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        condition.withLock {
            guard task === self.task else { return }
            if let code = (error as? URLError)?.code { fail(Self.failure(for: code)) } else if error != nil { fail(.network(0)) }
            isDone = true
            condition.broadcast()
        }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        condition.withLock {
            invalidated = true
            condition.broadcast()
        }
    }

    /// Lock held. The first reason wins.
    private func fail(_ reason: Failure) {
        if failure == nil { failure = reason }
        condition.broadcast()
    }

    static func failure(for code: URLError.Code) -> Failure {
        switch code {
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired, .appTransportSecurityRequiresSecureConnection:
            return .unusable("TLS error \(code.rawValue)")
        case .badServerResponse, .cannotParseResponse, .cannotDecodeRawData, .cannotDecodeContentData, .httpTooManyRedirects, .unsupportedURL:
            return .unusable("malformed response \(code.rawValue)")
        default:
            return .network(code.rawValue)
        }
    }
}
