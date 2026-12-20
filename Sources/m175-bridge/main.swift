import Foundation
import dnssd
import M175Core

setvbuf(stdout, nil, _IOLBF, 0)
func log(_ s: String) { print("\(Date().formatted(.iso8601)) \(s)") }
func fail(_ s: String) -> Never { log("fatal: \(s)"); exit(1) } // launchd restarts us

var options: [String: String] = [:]
var argv = Array(CommandLine.arguments.dropFirst())
while argv.count >= 2 { options[argv.removeFirst()] = argv.removeFirst() }
guard let host = options["--host"], let uuid = options["--uuid"] else {
    print("usage: m175-bridge --host <printer> --uuid <uuid> [--name <name>] [--printer-port 8289] [--listen-port 18289]")
    exit(2)
}
let name = options["--name"] ?? "HP LaserJet 100 colorMFP M175nw"
let bridge = Bridge(host: host, port: UInt16(options["--printer-port"] ?? "") ?? 8289, name: name, uuid: uuid)
bridge.log = log
bridge.trace = ProcessInfo.processInfo.environment["M175_TRACE"] != nil

let server: HTTPServer
do { server = try HTTPServer(port: UInt16(options["--listen-port"] ?? "") ?? 18289, handler: bridge.handle) } catch { fail("\(error)") }

// Advertise on the local-only interface: this Mac sees the scanner, the network does not.
let localOnly = UInt32.max // kDNSServiceInterfaceIndexLocalOnly
var txt = Data()
for entry in ["txtvers=1", "ty=\(name)", "rs=eSCL", "vers=2.63", "pdl=image/jpeg", "cs=color,grayscale", "is=platen,adf", "duplex=F", "UUID=\(uuid)"] {
    let bytes = Array(entry.utf8.prefix(255))
    txt.append(UInt8(bytes.count)); txt.append(contentsOf: bytes)
}
func check(_ e: DNSServiceErrorType, _ what: String) { if e != 0 { fail("\(what) failed (\(e))") } }

var connection: DNSServiceRef?
check(DNSServiceCreateConnection(&connection), "Bonjour connection")
check(DNSServiceSetDispatchQueue(connection, .main), "Bonjour queue")
var record: DNSRecordRef?
var loopback = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
check(DNSServiceRegisterRecord(connection, &record, DNSServiceFlags(kDNSServiceFlagsUnique), localOnly, Bridge.hostName,
                               UInt16(kDNSServiceType_A), UInt16(kDNSServiceClass_IN), 4, &loopback, 0,
                               { _, _, _, e, _ in check(e, "address registration") }, nil), "address registration")
var service: DNSServiceRef?
check(txt.withUnsafeBytes { raw in
    DNSServiceRegister(&service, 0, localOnly, name, "_uscan._tcp", "local", Bridge.hostName, server.port.bigEndian,
                       UInt16(raw.count), raw.baseAddress, { _, _, e, _, _, _, _ in check(e, "advertising"); log("scanner is available to this Mac") }, nil)
}, "advertising")
check(DNSServiceSetDispatchQueue(service, .main), "Bonjour queue")

log("bridging 127.0.0.1:\(server.port) to \(host)")
dispatchMain()
