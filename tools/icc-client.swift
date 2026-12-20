// Drives a scanner through Apple's ImageCaptureCore, exactly as Image Capture does.
// usage: icc-client <name-substring> list
//        icc-client <name-substring> scan <flatbed|feeder> <dpi> <color|gray> <outdir> [widthInches heightInches]
import Foundation
import ImageCaptureCore

let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: icc-client <name> list | scan <flatbed|feeder> <dpi> <color|gray> <outdir> [w h]"); exit(2) }
func log(_ s: String) { print(s); fflush(stdout) }

final class Client: NSObject, ICDeviceBrowserDelegate, ICScannerDeviceDelegate {
    let browser = ICDeviceBrowser()
    var scanner: ICScannerDevice?
    var started = false
    func start() {
        browser.delegate = self
        let raw = ICDeviceTypeMask.scanner.rawValue | ICDeviceLocationTypeMask.local.rawValue | ICDeviceLocationTypeMask.bonjour.rawValue | ICDeviceLocationTypeMask.shared.rawValue
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: raw)!
        browser.start()
    }
    func deviceBrowser(_ b: ICDeviceBrowser, didAdd d: ICDevice, moreComing: Bool) {
        log("found: \(d.name ?? "?") transport=\(d.transportType ?? "?")")
        guard scanner == nil, let s = d as? ICScannerDevice, (d.name ?? "").contains(args[1]) else { return }
        scanner = s; s.delegate = self; s.requestOpenSession()
    }
    func deviceBrowser(_ b: ICDeviceBrowser, didRemove d: ICDevice, moreGoing: Bool) { log("removed: \(d.name ?? "?")") }
    func didRemove(_ d: ICDevice) {}
    func device(_ d: ICDevice, didOpenSessionWithError e: Error?) { log("session open error=\(String(describing: e))"); if e != nil { exit(1) } }
    func device(_ d: ICDevice, didCloseSessionWithError e: Error?) {}
    func deviceDidBecomeReady(_ d: ICDevice) {
        guard let s = scanner else { return }
        log("ready; units=\(s.availableFunctionalUnitTypes)")
        let wantFeeder = args.count > 3 && args[3] == "feeder"
        s.requestSelect(wantFeeder ? .documentFeeder : .flatbed)
    }
    func scannerDevice(_ s: ICScannerDevice, didSelect u: ICScannerFunctionalUnit, error: Error?) {
        log("unit=\(u.type.rawValue) size=\(u.physicalSize) dpis=\(Array(u.supportedResolutions)) depths=\(Array(u.supportedBitDepths)) error=\(String(describing: error))")
        if args[2] == "list" { exit(error == nil ? 0 : 1) }
        let want: ICScannerFunctionalUnitType = args[3] == "feeder" ? .documentFeeder : .flatbed
        guard !started, u.type == want, u.physicalSize.width > 0 else { return }
        started = true
        u.resolution = Int(args[4])!
        u.pixelDataType = args[5] == "color" ? .RGB : .gray
        u.bitDepth = .depth8Bits
        u.measurementUnit = .inches
        let full = u.physicalSize
        u.scanArea = args.count > 8 ? NSRect(x: 0, y: 0, width: Double(args[7])!, height: Double(args[8])!) : NSRect(origin: .zero, size: full)
        s.transferMode = .fileBased
        s.downloadsDirectory = URL(fileURLWithPath: args[6])
        s.documentName = "scan"
        s.documentUTI = "public.jpeg"
        s.requestScan()
    }
    func scannerDevice(_ s: ICScannerDevice, didScanTo url: URL) { log("file: \(url.path)") }
    func scannerDevice(_ s: ICScannerDevice, didCompleteScanWithError e: Error?) { log("complete error=\(String(describing: e))"); exit(e == nil ? 0 : 1) }
    func device(_ d: ICDevice, didEncounterError e: Error?) { log("device error \(String(describing: e))") }
}
let c = Client(); c.start()
let limit = Double(ProcessInfo.processInfo.environment["ICC_TIMEOUT"] ?? "45")!
DispatchQueue.main.asyncAfter(deadline: .now() + limit) { log("TIMEOUT"); exit(3) }
RunLoop.main.run()
