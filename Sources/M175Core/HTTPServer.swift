import Foundation

public struct HTTPRequest {
    public var method: String
    public var path: String
    public var headers: [String: String]
    public var body: Data
}

/// Blocking HTTP/1.1 server, loopback only, one thread and one request per connection.
public final class HTTPServer {
    public final class Responder {
        private let fd: Int32
        private var chunked = false
        private(set) var started = false
        init(fd: Int32) { self.fd = fd }

        public func send(_ status: Int, type: String = "text/xml", headers: [String: String] = [:], body: Data = Data()) {
            head(status, headers.merging(["Content-Type": type, "Content-Length": "\(body.count)"]) { a, _ in a })
            _ = Socket.writeAll(fd, body)
        }
        public func startStream(type: String) {
            chunked = true
            head(200, ["Content-Type": type, "Transfer-Encoding": "chunked"])
        }
        /// Returns false once the client has gone away.
        public func write(_ data: Data) -> Bool {
            if data.isEmpty { return true }
            return Socket.writeAll(fd, Data("\(String(data.count, radix: 16))\r\n".utf8) + data + Data("\r\n".utf8))
        }
        /// Resets the connection. A plain close mid-stream looks like a complete image to macOS.
        public func abort() {
            var l = linger(l_onoff: 1, l_linger: 0)
            setsockopt(fd, SOL_SOCKET, SO_LINGER, &l, socklen_t(MemoryLayout<linger>.size))
        }
        public func endStream() { if chunked { _ = Socket.writeAll(fd, Data("0\r\n\r\n".utf8)) } }

        private func head(_ status: Int, _ headers: [String: String]) {
            started = true
            var s = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\nConnection: close\r\n"
            for (k, v) in headers { s += "\(k): \(v)\r\n" }
            _ = Socket.writeAll(fd, Data((s + "\r\n").utf8))
        }
    }

    public let port: UInt16
    private let fd: Int32

    /// Pass port 0 to let the system choose one.
    public init(port: UInt16, handler: @escaping (HTTPRequest, Responder) -> Void) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && listen(fd, 16) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        guard ok else { let e = errno; close(fd); throw SocketError("cannot listen on port \(port): \(String(cString: strerror(e)))") }
        self.port = UInt16(bigEndian: addr.sin_port)
        Thread.detachNewThread {
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { if errno == EINTR || errno == ECONNABORTED { continue }; return }
                Socket.configure(c, timeout: 30)
                Thread.detachNewThread {
                    defer { close(c) }
                    let reader = SocketReader(fd: c)
                    guard let r = Self.read(reader, c) else { return }
                    handler(r, Responder(fd: c))
                }
            }
        }
    }

    public func stop() { shutdown(fd, SHUT_RDWR); close(fd) }

    private static func read(_ reader: SocketReader, _ fd: Int32) -> HTTPRequest? {
        guard let first = try? reader.line() else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count == 3, let headers = try? reader.headers() else { return nil }
        if headers["expect"]?.lowercased() == "100-continue" { _ = Socket.writeAll(fd, Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
        var body = Data()
        guard (try? reader.body(headers: headers, untilClose: false, limit: 1 << 20) { body.append($0); return true }) != nil else { return nil }
        return HTTPRequest(method: String(parts[0]), path: String(parts[1]), headers: headers, body: body)
    }
}
