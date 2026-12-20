import Foundation

/// Incremental parser for DIME, the pre-MTOM Microsoft container this printer wraps images in.
/// Logical record 0 is a SOAP envelope; everything after it is image data, split over many chunks.
public struct DIMEParser {
    private var buf = Data()
    private var dataLeft = 0, padLeft = 0
    private var logicalRecord = -1
    private var previousWasChunked = false, isLast = false
    public private(set) var finished = false

    public init() {}

    /// Consumes bytes and returns whatever image data they completed.
    public mutating func feed(_ data: Data) throws -> Data {
        buf.append(data)
        var out = Data()
        var pos = buf.startIndex
        defer { buf = Data(buf[pos...]) }
        while !finished {
            let avail = buf.endIndex - pos
            if dataLeft > 0 {
                if avail == 0 { break }
                let n = min(avail, dataLeft)
                if logicalRecord > 0 { out.append(buf[pos..<pos + n]) }
                pos += n; dataLeft -= n
            } else if padLeft > 0 {
                if avail == 0 { break }
                let n = min(avail, padLeft)
                pos += n; padLeft -= n
            } else if isLast {
                finished = true
            } else {
                if avail < 12 { break }
                let h = [UInt8](buf[pos..<pos + 12])
                guard h[0] >> 3 == 1 else { throw SocketError("printer sent something that is not DIME v1") }
                func be16(_ i: Int) -> Int { Int(h[i]) << 8 | Int(h[i + 1]) }
                func padded(_ n: Int) -> Int { (n + 3) & ~3 }
                let header = 12 + padded(be16(2)) + padded(be16(4)) + padded(be16(6))
                if avail < header { break }
                pos += header
                dataLeft = be16(8) << 16 | be16(10)
                padLeft = padded(dataLeft) - dataLeft
                if !previousWasChunked { logicalRecord += 1 }
                previousWasChunked = h[0] & 1 != 0
                isLast = h[0] & 2 != 0
            }
        }
        return out
    }
}
