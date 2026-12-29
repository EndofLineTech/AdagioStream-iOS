import Foundation

/// A tiny HTTP server on 127.0.0.1 for live-radio tests: pacing, stalls, drops,
/// odd replies. Each connection runs `handler` on its own thread and is closed
/// when the handler returns.
final class LocalStreamServer: @unchecked Sendable {
    struct Request {
        let path: String
        let method: String
        /// Lowercased names.
        let headers: [String: String]
        let date: Date
        var body = Data()
    }

    final class Connection: @unchecked Sendable {
        fileprivate let fd: Int32
        let request: Request
        fileprivate init(fd: Int32, request: Request) { (self.fd, self.request) = (fd, request) }

        /// False once the client has hung up.
        @discardableResult
        func send(_ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var done = 0
                while done < raw.count {
                    let count = Darwin.send(fd, raw.baseAddress! + done, raw.count - done, 0)
                    guard count > 0 else { return false }
                    done += count
                }
                return true
            }
        }

        @discardableResult
        func head(_ status: String = "200 OK", _ headers: [String] = []) -> Bool {
            send(Data((["HTTP/1.1 \(status)", "Connection: close"] + headers + ["", ""]).joined(separator: "\r\n").utf8))
        }

        func reply(_ body: Data, type: String) {
            head("200 OK", ["Content-Type: \(type)", "Content-Length: \(body.count)"])
            send(body)
        }

        /// Sends `data` like a live station: `burst` seconds at once, then in
        /// real time. `stopAt`: seconds of audio after which to return.
        func stream(_ data: Data, bytesPerSecond: Double, burst: Double = 0, stopAt: Double = .infinity) {
            let start = Date()
            var sent = 0
            while sent < data.count, !isHungUp {
                let due = min(Date().timeIntervalSince(start) + burst, stopAt)
                let target = min(Int(due * bytesPerSecond), data.count)
                if target > sent, !send(data.subdata(in: sent..<target)) { return }
                sent = max(target, sent)
                if due >= stopAt { return }
                usleep(50_000)
            }
        }

        var isHungUp: Bool {
            var byte: UInt8 = 0
            let count = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
            return count == 0 || (count < 0 && errno != EAGAIN)
        }
    }

    let port: UInt16
    private let listener: Int32
    private let handler: (Connection) -> Void
    private let lock = NSLock()
    private var open: [Int32: Connection] = [:]
    private var _requests: [Request] = []
    private var _maxOpen = 0

    var requests: [Request] { lock.withLock { _requests } }
    func forgetRequests() { lock.withLock { _requests = [] } }
    /// Most connections the client ever had open at once.
    var maxOpen: Int { lock.withLock { _maxOpen } }

    init(_ handler: @escaping (Connection) -> Void) {
        self.handler = handler
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = listener
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(fd, $0, size)
                _ = listen(fd, 16)
                _ = getsockname(fd, $0, &size)
            }
        }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                guard let self else { close(client); return }
                self.serve(client)
            }
        }
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
        lock.withLock { open.keys.forEach { shutdown($0, SHUT_RDWR) } }
    }

    func url(_ path: String, user: String? = nil) -> URL {
        URL(string: "http://\(user.map { $0 + "@" } ?? "")127.0.0.1:\(port)\(path)")!
    }

    private func serve(_ client: Int32) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        Thread.detachNewThread { [self] in
            defer { close(client) }
            var head = Data(), buffer = [UInt8](repeating: 0, count: 4096)
            while head.range(of: Data("\r\n\r\n".utf8)) == nil {
                let count = recv(client, &buffer, buffer.count, 0)
                guard count > 0 else { return }
                head.append(contentsOf: buffer.prefix(count))
            }
            let lines = (String(bytes: head, encoding: .utf8) ?? "").components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ").map(String.init)
            let headers = Dictionary(lines.dropFirst().compactMap { line -> (String, String)? in
                line.firstIndex(of: ":").map { (line[..<$0].lowercased(), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces)) }
            }, uniquingKeysWith: { $1 })
            // A body left unread would reset the connection on close.
            let headLength = head.range(of: Data("\r\n\r\n".utf8))!.upperBound
            var body = Data(head[headLength...])
            var bodyLeft = (headers["content-length"].flatMap(Int.init) ?? 0) - body.count
            while bodyLeft > 0 {
                let count = recv(client, &buffer, min(bodyLeft, buffer.count), 0)
                guard count > 0 else { return }
                body.append(contentsOf: buffer.prefix(count))
                bodyLeft -= count
            }
            let request = Request(path: first[1], method: first[0], headers: headers, date: Date(), body: body)
            let connection = Connection(fd: client, request: request)
            lock.withLock {
                _requests.append(request)
                open[client] = connection
                _maxOpen = max(_maxOpen, open.values.filter { !$0.isHungUp }.count)
            }
            handler(connection)
            lock.withLock { open[client] = nil }
        }
    }
}
