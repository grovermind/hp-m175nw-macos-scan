import Foundation

/// Client for HP's pre-standard WS-Scan dialect (SOAP over HTTP, port 8289).
struct PrinterClient {
    let host: String, port: UInt16

    enum Page { case delivered, noMorePages }
    struct Job { let id: String, token: String }

    func paperInFeeder() throws -> Bool { try call("<wscn:GetScannerElements/>").text("PaperInADF") == "true" }
    func jobState(_ id: String) throws -> String { try call("<wscn:GetJobInfo><jobId>\(escapeXML(id))</jobId></wscn:GetJobInfo>").text("JobState") ?? "" }
    func cancel(_ job: Job) { _ = try? call("<wscn:CancelJobRequest>\(int("JobId", job.id))</wscn:CancelJobRequest>") }

    func createJob(_ s: ScanSettings) throws -> Job {
        let reply = try call("""
        <wscn:CreateScanJobRequest>\(string("ScanIdentifier", UUID().uuidString))<ScanTicket><JobDescription>\(string("JobOriginatingUserName", "mac"))\(string("JobName", "scan"))</JobDescription><DocumentParameters><Format>jfif</Format>\(int("ImagesToTransfer", s.feeder ? 0 : 1))<Exposure><AutoExposure xsi:type="xsd:boolean">true</AutoExposure><ExposureSettings>\(int("Contrast", 0))</ExposureSettings></Exposure><ContentType>Auto</ContentType>\(int("CompressionQualityFactor", 0))<InputSource>\(s.feeder ? "ADF" : "Platen")</InputSource><InputSize><InputMediaSize>\(int("Width", Hardware.width))\(int("Height", s.feeder ? Hardware.feederHeight : Hardware.platenHeight))</InputMediaSize></InputSize><MediaSides><MediaFront><Resolution>\(int("Width", s.dpi))\(int("Height", s.dpi))</Resolution><ScanRegion>\(int("ScanRegionXOffset", s.x))\(int("ScanRegionYOffset", s.y))\(int("ScanRegionHeight", s.height))\(int("ScanRegionWidth", s.width))</ScanRegion><ColorProcessing>\(s.color ? "RGB24" : "GrayScale8")</ColorProcessing></MediaFront></MediaSides></DocumentParameters>\(int("RetrieveImageTimeout", 60))</ScanTicket></wscn:CreateScanJobRequest>
        """)
        guard let id = reply.text("JobId"), let token = reply.text("JobToken") else { throw SocketError("printer did not return a job") }
        return Job(id: id, token: token)
    }

    /// Streams one page to `sink` as the scan head moves. `sink` returns false to abandon the page.
    func retrievePage(_ job: Job, sink: (Data) -> Bool) throws -> Page {
        var dime = DIMEParser(), errorBody = Data(), gotImage = false, abandoned = false
        let status = try post("<wscn:RetrieveImageRequest>\(int("JobId", job.id))\(string("JobToken", job.token))</wscn:RetrieveImageRequest>", timeout: 180) { status, chunk in
            if status >= 400 { errorBody.append(chunk); return true }
            let image = try dime.feed(chunk)
            if image.isEmpty { return true }
            gotImage = true
            if !sink(image) { abandoned = true; return false }
            return true
        }
        if abandoned { throw SocketError("the Mac stopped listening") }
        if status >= 400 {
            if String(decoding: errorBody, as: UTF8.self).contains("NoImagesAvailable") { return .noMorePages }
            throw fault(status, errorBody)
        }
        guard dime.finished else { throw SocketError("image was cut short") }
        return gotImage ? .delivered : .noMorePages
    }

    // MARK: SOAP plumbing

    private func int(_ n: String, _ v: CustomStringConvertible) -> String { "<\(n) xsi:type=\"xsd:int\">\(escapeXML("\(v)"))</\(n)>" }
    private func string(_ n: String, _ v: String) -> String { "<\(n) xsi:type=\"xsd:string\">\(escapeXML(v))</\(n)>" }

    private func fault(_ status: Int, _ body: Data) -> SocketError {
        let doc = try? parseXML(body)
        return SocketError("printer error \(status): \(doc?.text("Subcode") ?? "") \(doc?.text("Reason") ?? "")")
    }

    private func call(_ body: String) throws -> XMLDocument {
        var data = Data()
        let status = try post(body, timeout: 20) { data.append($1); return true }
        guard status < 400 else { throw fault(status, data) }
        return try parseXML(data)
    }

    private func post(_ body: String, timeout: Int, sink: (Int, Data) throws -> Bool) throws -> Int {
        let envelope = Data("""
        <?xml version="1.0" encoding="UTF-8"?><SOAP-ENV:Envelope xmlns:SOAP-ENV="http://www.w3.org/2003/05/soap-envelope" xmlns:SOAP-ENC="http://www.w3.org/2003/05/soap-encoding" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:wscn="http://tempuri.org/wscn.xsd"><SOAP-ENV:Body>\(body)</SOAP-ENV:Body></SOAP-ENV:Envelope>
        """.utf8)
        let fd = try Socket.connect(host: host, port: port, readTimeout: timeout)
        defer { close(fd) }
        let head = "POST / HTTP/1.1\r\nHost: \(host):\(port)\r\nContent-Type: application/soap+xml; charset=utf-8\r\nContent-Length: \(envelope.count)\r\nConnection: close\r\n\r\n"
        guard Socket.writeAll(fd, Data(head.utf8) + envelope) else { throw SocketError("printer closed the connection") }
        let reader = SocketReader(fd: fd)
        let parts = try reader.line().split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else { throw SocketError("printer sent a malformed reply") }
        try reader.body(headers: try reader.headers(), untilClose: true) { try sink(status, $0) }
        return status
    }
}
