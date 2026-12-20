import Foundation
@testable import M175Core

func dime(_ records: [(type: String, data: Data)], chunk: Int = 1000) -> Data {
    var out = Data()
    func rec(_ flags: UInt8, _ tnf: UInt8, _ type: String, _ data: Data) {
        func be16(_ n: Int) -> [UInt8] { [UInt8(n >> 8), UInt8(n & 255)] }
        func pad(_ d: Data) -> Data { d + Data(count: (4 - d.count % 4) % 4) }
        out.append(contentsOf: [0x08 | flags, tnf << 4] + be16(0) + be16(0) + be16(type.utf8.count) + be16(data.count >> 16) + be16(data.count & 0xffff))
        out.append(pad(Data(type.utf8))); out.append(pad(data))
    }
    for (i, r) in records.enumerated() {
        var rest = r.data, first = true
        repeat {
            let part = Data(rest.prefix(chunk)); rest = Data(rest.dropFirst(chunk))
            var f: UInt8 = 0
            if i == 0 && first { f |= 4 }
            if !rest.isEmpty { f |= 1 } else if i == records.count - 1 { f |= 2 }
            rec(f, first ? 1 : 0, first ? r.type : "", part); first = false
        } while !rest.isEmpty
    }
    return out
}

/// Speaks the printer's SOAP dialect, as captured from a real M175nw.
final class MockPrinter {
    var server: HTTPServer!
    var pages: [Data]
    var adfLoaded = false
    var truncate = false
    private(set) var requests: [String] = []
    private let lock = NSLock()
    init(pages: [Data]) throws { self.pages = pages; server = try HTTPServer(port: 0) { [unowned self] q, r in self.handle(q, r) } }
    func last(_ op: String) -> String? { lock.withLock { requests.last { $0.contains("<wscn:\(op)") } } }
    private func soap(_ s: String) -> Data { Data("<?xml version=\"1.0\"?><SOAP-ENV:Envelope xmlns:SOAP-ENV=\"http://www.w3.org/2003/05/soap-envelope\" xmlns:wscn=\"http://tempuri.org/wscn.xsd\"><SOAP-ENV:Body>\(s)</SOAP-ENV:Body></SOAP-ENV:Envelope>".utf8) }
    private func handle(_ q: HTTPRequest, _ r: HTTPServer.Responder) {
        let b = String(decoding: q.body, as: UTF8.self)
        lock.withLock { requests.append(b) }
        if b.contains("<wscn:GetScannerElements") {
            r.send(202, body: soap("<wscn:ScanElements><ScannerStatus><ScannerState>Stopped</ScannerState><ScanToStatus><PaperInADF>\(adfLoaded)</PaperInADF></ScanToStatus></ScannerStatus></wscn:ScanElements>"))
        } else if b.contains("<wscn:CreateScanJobRequest") {
            r.send(202, body: soap("<wscn:CreateScanJobResponseType><JobId>7</JobId><JobToken>tok-7</JobToken></wscn:CreateScanJobResponseType>"))
        } else if b.contains("<wscn:GetJobInfo") {
            r.send(202, body: soap("<wscn:JobSummaryType><JobState>\(pages.isEmpty ? "Completed" : "Processing")</JobState></wscn:JobSummaryType>"))
        } else if b.contains("<wscn:RetrieveImageRequest") {
            guard !pages.isEmpty else {
                return r.send(400, body: soap("<SOAP-ENV:Fault><SOAP-ENV:Code><SOAP-ENV:Value>SOAP-ENV:Sender</SOAP-ENV:Value><SOAP-ENV:Subcode><SOAP-ENV:Value>wscn:ClientErrorNoImagesAvailable</SOAP-ENV:Value></SOAP-ENV:Subcode></SOAP-ENV:Code></SOAP-ENV:Fault>"))
            }
            var m = dime([("http://www.w3.org/2003/05/soap-envelope", soap("<x/>")), ("image/jpeg", pages.removeFirst())])
            if truncate { m = m.prefix(m.count / 2) }
            r.startStream(type: "application/dime"); _ = r.write(m.prefix(777)); _ = r.write(Data(m.dropFirst(777))); r.endStream()
        } else { r.send(400, body: soap("")) }
    }
}
