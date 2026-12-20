import Foundation

/// Translates eSCL (what macOS speaks) into the printer's SOAP dialect.
public final class Bridge {
    private final class ActiveJob {
        let path: String, printerJob: PrinterClient.Job, feeder: Bool
        var pages = 0, transferring = false, lastUsed = Date()
        func info(_ state: String, _ reason: String) -> ESCL.JobInfo { .init(path: path, state: state, reason: reason, pages: pages) }
        init(path: String, printerJob: PrinterClient.Job, feeder: Bool) { self.path = path; self.printerJob = printerJob; self.feeder = feeder }
    }

    private let printer: PrinterClient
    private let name: String, uuid: String
    private let lock = NSLock()
    private var job: ActiveJob?
    private var lastJob: ESCL.JobInfo? // most recent finished job, still listed in the status
    private var creating = false
    private var paperInFeeder = false
    public var log: (String) -> Void = { _ in }
    public var trace = false

    public init(host: String, port: UInt16, name: String, uuid: String) {
        printer = PrinterClient(host: host, port: port)
        self.name = name
        self.uuid = uuid
    }

    public func handle(_ q: HTTPRequest, _ r: HTTPServer.Responder) {
        // Refuse unknown host names so a web page cannot reach the scanner through DNS rebinding.
        let host = (q.headers["host"] ?? "").split(separator: ":").first.map { $0.lowercased() } ?? ""
        guard ["127.0.0.1", "localhost", Self.hostName, Self.hostName + "."].contains(host) else { return r.send(403) }
        // Browsers add these; Apple's scanner client does not. Stops web pages from starting scans.
        guard q.headers["origin"] == nil, ["none", nil].contains(q.headers["sec-fetch-site"]) else { return r.send(403) }
        if q.method == "POST" {
            let type = (q.headers["content-type"] ?? "").split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
            guard ["text/xml", "application/xml"].contains(type) else { return r.send(415) }
        }

        if trace { log("\(q.method) \(q.path) \(q.headers) \(String(decoding: q.body, as: UTF8.self))") }
        switch (q.method, q.path) {
        case ("GET", "/eSCL/ScannerCapabilities"): r.send(200, body: ESCL.capabilities(name: name, uuid: uuid))
        case ("GET", "/eSCL/ScannerStatus"): status(r)
        case ("POST", "/eSCL/ScanJobs"): create(q, r)
        case ("GET", let p) where p.hasSuffix("/NextDocument"): nextDocument(String(p.dropLast("/NextDocument".count)), r)
        case ("DELETE", let p): cancel(p, r)
        default: r.send(404)
        }
    }

    /// Name the service is advertised under; it resolves to 127.0.0.1 on this Mac only.
    public static let hostName = "m175nw-bridge.local"

    /// The current job, dropping one the Mac abandoned (the printer gives up after 60 s too).
    private func activeJob() -> ActiveJob? {
        if let j = job, !j.transferring, Date().timeIntervalSince(j.lastUsed) > 90 { job = nil }
        return job
    }

    private func status(_ r: HTTPServer.Responder) {
        // The printer answers slowly mid-scan, so use what we already know while a job is running.
        let (busy, known, info) = lock.withLock { () -> (Bool, Bool, ESCL.JobInfo?) in
            let active = activeJob()
            return (active != nil || creating, paperInFeeder, active?.info("Processing", "JobScanning") ?? lastJob)
        }
        if busy { return r.send(200, body: ESCL.status(busy: true, paperInFeeder: known, job: info)) }
        do {
            let loaded = try printer.paperInFeeder()
            lock.withLock { paperInFeeder = loaded }
            r.send(200, body: ESCL.status(busy: false, paperInFeeder: loaded, job: info))
        } catch { log("status: \(error)"); r.send(503) }
    }

    private func create(_ q: HTTPRequest, _ r: HTTPServer.Responder) {
        let settings: ScanSettings
        do { settings = try ScanSettings(escl: q.body) } catch { log("rejected settings: \(error)"); return r.send(400) }
        let free = lock.withLock { () -> Bool in
            if activeJob() != nil || creating { return false }
            creating = true
            return true
        }
        guard free else { return r.send(503, headers: ["Retry-After": "5"]) }
        defer { lock.withLock { creating = false } }
        do {
            if settings.feeder {
                let loaded = try printer.paperInFeeder()
                lock.withLock { paperInFeeder = loaded }
                guard loaded else { return r.send(409) }
            }
            let path = "/eSCL/ScanJobs/\(UUID().uuidString.lowercased())"
            let created = ActiveJob(path: path, printerJob: try printer.createJob(settings), feeder: settings.feeder)
            lock.withLock { job = created }
            log("job started: \(settings.feeder ? "feeder" : "flatbed") \(settings.dpi) dpi \(settings.color ? "color" : "gray")")
            r.send(201, headers: ["Location": "http://\(q.headers["host"]!)\(path)"])
        } catch { log("create: \(error)"); r.send(503) }
    }

    private func nextDocument(_ path: String, _ r: HTTPServer.Responder) {
        let current = lock.withLock { () -> ActiveJob? in
            guard let j = activeJob(), j.path == path, !j.transferring else { return nil }
            j.transferring = true
            return j
        }
        guard let j = current else { return r.send(404) }
        var done = true, failed = false
        defer {
            lock.withLock {
                j.transferring = false
                j.lastUsed = Date()
                if done, job === j {
                    job = nil
                    lastJob = failed ? j.info("Aborted", "AbortedBySystem") : j.info("Completed", "JobCompletedSuccessfully")
                }
            }
        }
        do {
            if j.pages > 0, !["Pending", "Processing"].contains(try printer.jobState(j.printerJob.id)) {
                log("job finished: \(j.pages) page(s)")
                return r.send(404)
            }
            let page = try printer.retrievePage(j.printerJob) { data in
                if !r.started { r.startStream(type: "image/jpeg") }
                return r.write(data)
            }
            guard page == .delivered else { log("job finished: \(j.pages) page(s)"); return r.send(404) }
            j.pages += 1
            done = !j.feeder
            r.endStream()
        } catch {
            failed = true
            log("page \(j.pages + 1): \(error)")
            printer.cancel(j.printerJob)
            if r.started { r.abort() } else { r.send(503) }
        }
    }

    private func cancel(_ path: String, _ r: HTTPServer.Responder) {
        let found = lock.withLock { () -> ActiveJob? in
            guard let j = job, j.path == path else { return nil }
            job = nil
            lastJob = j.info("Canceled", "JobCanceledByUser")
            return j
        }
        guard let j = found else { return r.send(404) }
        printer.cancel(j.printerJob)
        log("job cancelled")
        r.send(200)
    }
}
