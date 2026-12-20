import XCTest
@testable import M175Core

func settingsXML(source: String = "Platen", dpi: Int = 300, mode: String = "RGB24", region: String = "<pwg:Height>3507</pwg:Height><pwg:Width>2550</pwg:Width><pwg:XOffset>0</pwg:XOffset><pwg:YOffset>0</pwg:YOffset>") -> Data {
    Data("""
    <?xml version="1.0"?><scan:ScanSettings xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm"><pwg:ScanRegions><pwg:ScanRegion><pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits>\(region)</pwg:ScanRegion></pwg:ScanRegions><pwg:InputSource>\(source)</pwg:InputSource><scan:XResolution>\(dpi)</scan:XResolution><scan:YResolution>\(dpi)</scan:YResolution><scan:ColorMode>\(mode)</scan:ColorMode></scan:ScanSettings>
    """.utf8)
}

final class DIMETests: XCTestCase {
    let image = Data((0..<5003).map { UInt8($0 & 255) })
    func testReassemblesImageWhenFedOneByteAtATime() throws {
        var p = DIMEParser(), out = Data()
        for b in dime([("soap", Data("<xml/>".utf8)), ("image/jpeg", image)]) { out += try p.feed(Data([b])) }
        XCTAssertEqual(out, image); XCTAssertTrue(p.finished)
    }
    func testChunkedSoapRecordIsNotMistakenForImage() throws {
        var p = DIMEParser()
        XCTAssertEqual(try p.feed(dime([("soap", Data(count: 2500)), ("image/jpeg", image)])), image)
    }
    func testTruncatedMessageIsNotFinished() throws {
        var p = DIMEParser(); let m = dime([("soap", Data("x".utf8)), ("image/jpeg", image)])
        _ = try p.feed(m.dropLast(100)); XCTAssertFalse(p.finished)
    }
    func testRejectsNonDIME() { var p = DIMEParser(); XCTAssertThrowsError(try p.feed(Data("HTTP garbage here".utf8))) }
}

final class SettingsTests: XCTestCase {
    func testConvertsRegionToThousandthsOfAnInch() throws {
        let s = try ScanSettings(escl: settingsXML(dpi: 150, mode: "Grayscale8", region: "<pwg:Height>600</pwg:Height><pwg:Width>900</pwg:Width><pwg:XOffset>300</pwg:XOffset><pwg:YOffset>150</pwg:YOffset>"))
        XCTAssertEqual([s.x, s.y, s.width, s.height, s.dpi], [1000, 500, 3000, 2000, 150]); XCTAssertFalse(s.color); XCTAssertFalse(s.feeder)
    }
    func testClampsRegionToTheGlass() throws {
        let s = try ScanSettings(escl: settingsXML(region: "<pwg:Height>9999</pwg:Height><pwg:Width>9999</pwg:Width><pwg:XOffset>300</pwg:XOffset><pwg:YOffset>0</pwg:YOffset>"))
        XCTAssertEqual([s.x, s.width, s.height], [1000, 7500, 11690])
    }
    func testRejectsUnsupportedResolution() {
        XCTAssertThrowsError(try ScanSettings(escl: settingsXML(dpi: 123)))
        XCTAssertThrowsError(try ScanSettings(escl: settingsXML(source: "Feeder", dpi: 600)))
    }
    func testRejectsNonFiniteRegion() {
        for bad in ["nan", "inf"] { XCTAssertThrowsError(try ScanSettings(escl: settingsXML(region: "<pwg:XOffset>\(bad)</pwg:XOffset>")), bad) }
    }
    func testRejectsMalformedXML() { XCTAssertThrowsError(try ScanSettings(escl: Data("nope".utf8))) }
}

final class BridgeTests: XCTestCase {
    let page1 = Data([0xff, 0xd8]) + Data(repeating: 1, count: 4001), page2 = Data([0xff, 0xd8]) + Data(repeating: 2, count: 3000)
    var printer: MockPrinter!, server: HTTPServer!
    func start(_ pages: [Data]) throws {
        printer = try MockPrinter(pages: pages)
        let b = Bridge(host: "127.0.0.1", port: printer.server.port, name: "Test & Scanner", uuid: "u-1")
        server = try HTTPServer(port: 0, handler: b.handle)
    }
    override func tearDown() { server?.stop(); printer?.server.stop() }
    func call(_ method: String, _ path: String, body: Data? = nil, host: String? = nil, headers: [String: String] = [:]) async throws -> (Int, Data, HTTPURLResponse) {
        var q = URLRequest(url: URL(string: path.hasPrefix("http") ? path : "http://127.0.0.1:\(server.port)\(path)")!, timeoutInterval: 10)
        q.httpMethod = method; q.httpBody = body
        if body != nil { q.setValue("text/xml", forHTTPHeaderField: "Content-Type") }
        for (k, v) in headers { q.setValue(v, forHTTPHeaderField: k) }
        if let host { q.setValue(host, forHTTPHeaderField: "Host") }
        let (d, r) = try await URLSession.shared.data(for: q); let h = r as! HTTPURLResponse
        return (h.statusCode, d, h)
    }
    func createJob(_ xml: Data) async throws -> String {
        let (s, _, h) = try await call("POST", "/eSCL/ScanJobs", body: xml); XCTAssertEqual(s, 201)
        return try XCTUnwrap(h.value(forHTTPHeaderField: "Location"))
    }
    func testCapabilitiesAreValidXMLWithBothSources() async throws {
        try start([]); let (s, d, _) = try await call("GET", "/eSCL/ScannerCapabilities"); XCTAssertEqual(s, 200)
        let x = try XMLDocument(data: d)
        XCTAssertEqual(try x.nodes(forXPath: "//*[local-name()='MakeAndModel']").first?.stringValue, "Test & Scanner")
        XCTAssertEqual(try x.nodes(forXPath: "//*[local-name()='PlatenInputCaps' or local-name()='AdfSimplexInputCaps']").count, 2)
    }
    func testStatusIsIdleAndReportsPaperInFeeder() async throws {
        try start([]); printer.adfLoaded = true
        let s = String(decoding: try await call("GET", "/eSCL/ScannerStatus").1, as: UTF8.self)
        XCTAssertTrue(s.contains("<pwg:State>Idle<")); XCTAssertTrue(s.contains("ScannerAdfLoaded"))
    }
    func testStatusIs503WhenPrinterIsOff() async throws {
        try start([]); printer.server.stop(); let s = try await call("GET", "/eSCL/ScannerStatus").0; XCTAssertEqual(s, 503)
    }
    func testFlatbedScanDeliversOnePageThen404() async throws {
        try start([page1]); let job = try await createJob(settingsXML(dpi: 600, mode: "Grayscale8"))
        let (s, d, h) = try await call("GET", job + "/NextDocument")
        XCTAssertEqual(s, 200); XCTAssertEqual(d, page1); XCTAssertEqual(h.mimeType, "image/jpeg")
        let next = try await call("GET", job + "/NextDocument").0; XCTAssertEqual(next, 404)
        let sent = try XCTUnwrap(printer.last("CreateScanJobRequest"))
        for want in ["GrayScale8", ">Platen<", ">600<", ">11690<", ">jfif<"] { XCTAssertTrue(sent.contains(want), want) }
        XCTAssertTrue(try XCTUnwrap(printer.last("RetrieveImageRequest")).contains("tok-7"))
    }
    func testFeederDeliversEveryPage() async throws {
        try start([page1, page2]); printer.adfLoaded = true; let job = try await createJob(settingsXML(source: "Feeder"))
        let a = try await call("GET", job + "/NextDocument").1, b = try await call("GET", job + "/NextDocument").1
        XCTAssertEqual([a, b], [page1, page2])
        let end = try await call("GET", job + "/NextDocument").0; XCTAssertEqual(end, 404)
        XCTAssertTrue(try XCTUnwrap(printer.last("CreateScanJobRequest")).contains(">ADF<"))
    }
    func testEmptyFeederIsRefused() async throws {
        try start([]); let s = try await call("POST", "/eSCL/ScanJobs", body: settingsXML(source: "Feeder")).0; XCTAssertEqual(s, 409)
    }
    func testSecondJobIsRefusedWhileOneIsActiveAndAllowedAfterDelete() async throws {
        try start([page1]); let job = try await createJob(settingsXML())
        let busy = try await call("POST", "/eSCL/ScanJobs", body: settingsXML()).0; XCTAssertEqual(busy, 503)
        let st = String(decoding: try await call("GET", "/eSCL/ScannerStatus").1, as: UTF8.self); XCTAssertTrue(st.contains("<pwg:State>Processing<"))
        let del = try await call("DELETE", job).0; XCTAssertEqual(del, 200)
        XCTAssertNotNil(printer.last("CancelJobRequest")); _ = try await createJob(settingsXML())
    }
    func testStatusListsTheJobUntilItsPageIsDelivered() async throws {
        try start([page1]); let job = try await createJob(settingsXML())
        func status() async throws -> XMLDocument { try XMLDocument(data: try await call("GET", "/eSCL/ScannerStatus").1) }
        var st = try await status()
        XCTAssertEqual(st.text("JobUri"), URL(string: job)!.path); XCTAssertEqual(st.text("JobState"), "Processing"); XCTAssertEqual(st.text("ImagesToTransfer"), "1")
        _ = try await call("GET", job + "/NextDocument")
        st = try await status()
        XCTAssertEqual(st.text("State"), "Idle"); XCTAssertEqual(st.text("JobState"), "Completed"); XCTAssertEqual(st.text("ImagesCompleted"), "1")
    }
    func testTruncatedImageIsAnErrorNotAShortSuccess() async throws {
        try start([page1]); printer.truncate = true; let job = try await createJob(settingsXML())
        do { let r = try await call("GET", job + "/NextDocument"); XCTAssertNotEqual(r.0, 200) } catch is URLError {}
    }
    func testBadSettingsAreRejectedWithoutTouchingThePrinter() async throws {
        try start([page1]); let s = try await call("POST", "/eSCL/ScanJobs", body: Data("junk".utf8)).0
        XCTAssertEqual(s, 400); XCTAssertNil(printer.last("CreateScanJobRequest"))
    }
    func testForeignHostHeaderIsRefused() async throws {
        try start([]); let s = try await call("GET", "/eSCL/ScannerStatus", host: "evil.example").0; XCTAssertEqual(s, 403)
    }
    func testWebPagesCannotStartScans() async throws {
        try start([page1])
        for h in [["Origin": "https://evil.example"], ["Sec-Fetch-Site": "cross-site"], ["Content-Type": "text/plain"]] {
            let s = try await call("POST", "/eSCL/ScanJobs", body: settingsXML(), headers: h).0
            XCTAssertTrue([403, 415].contains(s), "\(h) gave \(s)")
        }
        XCTAssertNil(printer.last("CreateScanJobRequest"))
    }
    func testHugeChunkSizeDoesNotCrashTheServer() async throws {
        try start([])
        let fd = try Socket.connect(host: "127.0.0.1", port: server.port, readTimeout: 2)
        defer { close(fd) }
        XCTAssertTrue(Socket.writeAll(fd, Data("POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nx\r\n7fffffffffffffff\r\n".utf8)))
        var b: UInt8 = 0
        XCTAssertEqual(read(fd, &b, 1), 0) // refused by closing
        let s = try await call("GET", "/eSCL/ScannerStatus").0; XCTAssertEqual(s, 200)
    }
}
