// t96.24 — Shared network-stub harness.
//
// Originally defined in NavidromeAPITests.swift but consumed by
// NavidromeLibraryViewModelTests and XtreamCodesAPITests too; moved to
// TestSupport since it's a cross-file dependency, not a private helper.

import XCTest

// MARK: - URLProtocol stub for injected sessions

/// A URLProtocol subclass that intercepts requests and returns pre-configured
/// fixture data without hitting the network.  One instance is registered per
/// test via `MockURLProtocolHandler.register` and cleared in tearDown.
final class MockURLProtocolHandler: URLProtocol {

    // MARK: - Per-test configuration

    struct Response {
        let data: Data
        /// -1: the network fails.
        let statusCode: Int
        let headers: [String: String]
        /// When set, the answer waits for it (up to 3 s) without blocking other requests.
        var gate: DispatchSemaphore?

        init(data: Data, statusCode: Int = 200, headers: [String: String] = [:]) {
            self.data = data
            self.statusCode = statusCode
            self.headers = headers
        }

        init(json: String, statusCode: Int = 200, gate: DispatchSemaphore? = nil) {
            self.init(data: Data(json.utf8), statusCode: statusCode)
            self.gate = gate
        }
    }

    /// Requests captured during the test — indexed by invocation order.
    static var capturedRequests: [URLRequest] = []
    /// Responses to return — each call pops the first entry; last entry repeats.
    static var responseQueue: [Response] = []
    /// When non-nil, throw this error instead of returning a response.
    static var stubbedError: Error?
    /// When set, routes each request to a response by inspecting it — needed for
    /// concurrent tests where the flat `responseQueue` order is nondeterministic.
    static var responder: ((URLRequest) -> Response)?
    /// Serializes captured-request bookkeeping under concurrent loads.
    private static let lock = NSLock()

    static func reset() {
        capturedRequests = []
        responseQueue = []
        stubbedError = nil
        responder = nil
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocolHandler.self]
        config.timeoutIntervalForRequest = 5
        return URLSession(configuration: config)
    }

    // MARK: - URLProtocol

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // URLSession hands a POST body over as a stream; keep it as Data so
        // tests can read what was sent.
        var captured = request
        if captured.httpBody == nil, let stream = request.httpBodyStream {
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            stream.open()
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 {
                body.append(buffer, count: n)
            }
            stream.close()
            captured.httpBody = body
        }
        MockURLProtocolHandler.lock.lock()
        MockURLProtocolHandler.capturedRequests.append(captured)

        if let error = MockURLProtocolHandler.stubbedError {
            MockURLProtocolHandler.lock.unlock()
            client?.urlProtocol(self, didFailWithError: error)
            return
        }

        let response: MockURLProtocolHandler.Response
        if let responder = MockURLProtocolHandler.responder {
            response = responder(captured)  // with the POST body read
        } else if MockURLProtocolHandler.responseQueue.count > 1 {
            response = MockURLProtocolHandler.responseQueue.removeFirst()
        } else {
            response = MockURLProtocolHandler.responseQueue.first ?? Response(json: "{}")
        }
        MockURLProtocolHandler.lock.unlock()
        // A gated answer waits off this thread: URLSession starts every request
        // on one thread, so blocking it would hold up the others.
        if let gate = response.gate {
            DispatchQueue.global().async {
                _ = gate.wait(timeout: .now() + 3)
                self.deliver(response)
            }
        } else {
            deliver(response)
        }
    }

    private func deliver(_ response: Response) {
        if response.statusCode == -1 {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet, userInfo: [
                NSURLErrorFailingURLStringErrorKey: request.url?.absoluteString ?? ""]))  // as the real ones have
            return
        }

        let http = HTTPURLResponse(
            url: request.url!,
            statusCode: response.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: response.headers
        )!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
