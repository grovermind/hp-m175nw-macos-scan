import Foundation

public struct SocketError: Error, CustomStringConvertible {
    public let description: String
    init(_ d: String) { description = d }
}

enum Socket {
    static func configure(_ fd: Int32, timeout: Int) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    /// Tries every address the name resolves to, allowing each a few seconds.
    static func connect(host: String, port: UInt16, readTimeout: Int) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, "\(port)", &hints, &list)
        guard rc == 0 else { throw SocketError("cannot resolve \(host): \(String(cString: gai_strerror(rc)))") }
        defer { freeaddrinfo(list) }
        var last = "no address"
        var cur = list
        while let ai = cur {
            cur = ai.pointee.ai_next
            let fd = socket(ai.pointee.ai_family, SOCK_STREAM, 0)
            if fd < 0 { continue }
            let flags = fcntl(fd, F_GETFL)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            var err: Int32 = 0
            if Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) != 0 {
                err = errno
                if err == EINPROGRESS {
                    var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&p, 1, 4000) > 0 {
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
                    } else { err = ETIMEDOUT }
                }
            }
            if err == 0 {
                _ = fcntl(fd, F_SETFL, flags)
                configure(fd, timeout: readTimeout)
                return fd
            }
            last = String(cString: strerror(err))
            close(fd)
        }
        throw SocketError("cannot connect to \(host):\(port): \(last)")
    }
}

/// Buffered reader with HTTP framing (headers, Content-Length, chunked).
final class SocketReader {
    private let fd: Int32
    private var buf = Data()
    init(fd: Int32) { self.fd = fd }

    private func fill() throws -> Bool {
        var tmp = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n > 0 { buf.append(contentsOf: tmp[0..<n]); return true }
            if n == 0 { return false }
            if errno == EINTR { continue }
            throw SocketError(errno == EAGAIN ? "timed out waiting for data" : String(cString: strerror(errno)))
        }
    }

    func line() throws -> String {
        while true {
            if let i = buf.firstIndex(of: 10) {
                var l = buf[buf.startIndex..<i]
                if l.last == 13 { l = l.dropLast() }
                let s = String(decoding: l, as: UTF8.self)
                buf = Data(buf[(i + 1)...])
                return s
            }
            if buf.count > 65536 { throw SocketError("header line too long") }
            if try !fill() { throw SocketError("connection closed early") }
        }
    }

    func headers() throws -> [String: String] {
        var h: [String: String] = [:]
        while true {
            let l = try line()
            if l.isEmpty { return h }
            if h.count > 100 { throw SocketError("too many headers") }
            if let c = l.firstIndex(of: ":") {
                h[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
            }
        }
    }

    /// Streams the body to `sink`, which returns false to stop early.
    func body(headers: [String: String], untilClose: Bool, limit: Int = .max, sink: (Data) throws -> Bool) throws {
        var total = 0
        func take(_ count: Int) throws -> Bool {
            guard count <= limit - total else { throw SocketError("body too large") } // cannot overflow
            total += count
            var left = count
            while left > 0 {
                if buf.isEmpty, try !fill() { throw SocketError("connection closed early") }
                let part = Data(buf.prefix(left))
                buf = Data(buf.dropFirst(part.count))
                left -= part.count
                if try !sink(part) { return false }
            }
            return true
        }
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            while true {
                let size = try line().split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                guard let n = Int(size, radix: 16), n >= 0 else { throw SocketError("bad chunk size") }
                if n == 0 { while try !line().isEmpty {}; return }
                if try !take(n) { return }
                _ = try line()
            }
        } else if let l = headers["content-length"] {
            guard let n = Int(l), n >= 0 else { throw SocketError("bad content length") }
            _ = try take(n)
        } else if untilClose {
            repeat {
                if !buf.isEmpty { let part = buf; buf = Data(); if try !sink(part) { return } }
            } while try fill()
        }
    }
}
