import Foundation

/// Records live radio into a rolling `TimeShiftStore` from the moment it is
/// paused or interrupted, and keeps recording while the listener plays behind
/// live. AudioPlayerService owns playback and every state transition.
@MainActor
public final class TimeShiftBufferService {
    public static let shared = TimeShiftBufferService()

    /// The current recording, live or frozen. nil = no buffer.
    private(set) var store: TimeShiftStore?

    private let log = DebugLogger.shared
    private var session: URLSession?
    private var hasRetried = false
    private var bytesAtRetry: Int64 = 0

    private init() {
        // Builds before 259 left named files behind when killed mid-capture;
        // current captures are unlinked as soon as they open.
        let temp = FileManager.default.temporaryDirectory
        let files = (try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix("timeshift-") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Starts a new recording whose first byte stands for broadcast time `start`.
    public func startCapture(for channel: Channel, from start: Date = Date()) {
        discard()
        #if os(tvOS)
        // The tvOS player has no LIVE control, so radio there pauses plainly.
        return
        #else
        guard let store = TimeShiftStore(start: start) else {
            log.log("No time-shift buffer: couldn't create the file (errno \(errno))", category: .timeShift)
            return
        }
        self.store = store
        hasRetried = false
        log.log("Starting time-shift capture for \"\(channel.name)\"", category: .timeShift)
        // Let the server see the player's connection close first: providers
        // often allow a single connection per account.
        connect(to: channel.streamURL, store: store, after: 0.3)
        #endif
    }

    /// Stops recording and drops the buffer. Its disk space is released as
    /// soon as any reader lets go too.
    public func discard() {
        guard let store else { return }
        log.log("Discarding time-shift buffer (\(store.snapshot.bytes) bytes)", category: .timeShift)
        session?.invalidateAndCancel()
        session = nil
        store.finish()
        self.store = nil
    }

    /// Newest audio available: the live edge while recording, the last
    /// captured moment once frozen.
    func edge(now: Date) -> Date? {
        guard let snapshot = store?.snapshot else { return nil }
        return snapshot.finished ? snapshot.lastArrival : now
    }

    private func connect(to url: URL, store: TimeShiftStore, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.store === store else { return }
            let config = URLSessionConfiguration.default
            config.urlCache = nil
            config.timeoutIntervalForRequest = 10  // between packets
            config.timeoutIntervalForResource = 7 * 24 * 3600
            config.httpAdditionalHeaders = ["User-Agent": "AdagioStream/1.0"]
            let delegate = CaptureDelegate(store: store) { [weak self] outcome in
                Task { @MainActor in self?.captureEnded(outcome, url: url, store: store) }
            }
            self.session?.invalidateAndCancel()
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            self.session = session
            session.dataTask(with: url).resume()
        }
    }

    private func captureEnded(_ outcome: CaptureDelegate.Outcome, url: URL, store: TimeShiftStore) {
        guard self.store === store else { return }
        session?.finishTasksAndInvalidate()
        session = nil
        let bytes = store.snapshot.bytes
        // One retry per drop: a retry that went on to record real audio earns
        // the next drop its own.
        if hasRetried, store.snapshot.bytes - bytesAtRetry >= Constants.TimeShift.minBytes { hasRetried = false }
        if case .dropped(let reason) = outcome, !hasRetried {
            log.log("Time-shift capture dropped (\(reason)) after \(bytes) bytes, retrying once", category: .timeShift)
            hasRetried = true
            bytesAtRetry = bytes
            connect(to: url, store: store, after: Constants.TimeShift.retryDelay)
        } else {
            log.log("Time-shift capture over (\(outcome)), buffer frozen at \(bytes) bytes", category: .timeShift)
            store.finish()
        }
    }
}

/// Writes one capture connection into the store, on URLSession's serial
/// delegate queue, and reports once how it ended.
private final class CaptureDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Outcome: CustomStringConvertible {
        case dropped(String)
        /// Not a byte stream that can be cut and replayed (HLS playlist, Ogg…).
        case unsupportedFormat
        /// Disk full, or a hole in the broadcast.
        case storeClosed

        var description: String {
            switch self {
            case .dropped(let reason): return "dropped: \(reason)"
            case .unsupportedFormat: return "format can't be buffered"
            case .storeClosed: return "storage full or broadcast gap"
            }
        }
    }

    private let store: TimeShiftStore
    private let onEnd: @Sendable (Outcome) -> Void
    private var outcome: Outcome?
    private var checkedFormat = false

    init(store: TimeShiftStore, onEnd: @escaping @Sendable (Outcome) -> Void) {
        self.store = store
        self.onEnd = onEnd
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
            outcome = .dropped("HTTP \(status)")
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard outcome == nil else { return }
        if !checkedFormat {
            checkedFormat = true
            if !TimeShift.canBuffer(mimeType: dataTask.response?.mimeType, firstBytes: data) { outcome = .unsupportedFormat }
        }
        if outcome == nil, !store.append(data, at: Date()) { outcome = .storeClosed }
        if outcome != nil { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Only the code: descriptions can embed the stream URL.
        let reason = (error as NSError?).map { "error \($0.code)" } ?? "server closed"
        onEnd(outcome ?? .dropped(reason))
    }
}
