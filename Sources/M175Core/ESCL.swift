import Foundation

extension XMLNode {
    /// First descendant with this local name, ignoring namespace prefixes.
    func text(_ name: String) -> String? {
        (try? nodes(forXPath: ".//*[local-name()='\(name)']"))?.first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

func parseXML(_ d: Data) throws -> XMLDocument { try XMLDocument(data: d, options: [.nodeLoadExternalEntitiesNever]) }
func escapeXML(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
}

/// What the hardware can do. Lengths are in thousandths of an inch, the printer's unit.
enum Hardware {
    static let width = 8500, platenHeight = 11690, feederHeight = 15000, minimum = 1920
    static let platenDPI = [75, 100, 150, 200, 300, 600], feederDPI = [75, 100, 150, 200, 300]
}

/// A scan request from the Mac, converted to the printer's units.
public struct ScanSettings: Equatable {
    public var feeder: Bool, dpi: Int, color: Bool
    public var x: Int, y: Int, width: Int, height: Int

    public init(escl: Data) throws {
        let doc = try parseXML(escl)
        feeder = doc.text("InputSource") == "Feeder"
        dpi = Int(doc.text("XResolution") ?? "") ?? 300
        guard (feeder ? Hardware.feederDPI : Hardware.platenDPI).contains(dpi) else { throw SocketError("unsupported resolution \(dpi)") }
        color = doc.text("ColorMode").map { $0.hasPrefix("RGB") } ?? true

        let maxHeight = feeder ? Hardware.feederHeight : Hardware.platenHeight
        // eSCL regions are in 1/300 inch.
        func length(_ name: String) throws -> Int? {
            guard let v = doc.text(name).flatMap({ Double($0) }) else { return nil }
            guard v.isFinite else { throw SocketError("invalid \(name)") }
            return Int((min(max(v, 0), 100_000) * 10 / 3).rounded())
        }
        x = min(try length("XOffset") ?? 0, Hardware.width - 1)
        y = min(try length("YOffset") ?? 0, maxHeight - 1)
        width = min(try length("Width") ?? Hardware.width, Hardware.width - x)
        height = min(try length("Height") ?? maxHeight, maxHeight - y)
        guard width > 0, height > 0 else { throw SocketError("empty scan region") }
    }
}

enum ESCL {
    private static let namespaces = #"xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm""#
    private static func px(_ thousandths: Int) -> Int { thousandths * 3 / 10 }

    static func capabilities(name: String, uuid: String) -> Data {
        func caps(_ tag: String, _ maxHeight: Int, _ dpis: [Int]) -> String {
            let resolutions = dpis.map { "<scan:DiscreteResolution><scan:XResolution>\($0)</scan:XResolution><scan:YResolution>\($0)</scan:YResolution></scan:DiscreteResolution>" }.joined()
            return """
            <scan:\(tag)><scan:MinWidth>\(px(Hardware.minimum))</scan:MinWidth><scan:MaxWidth>\(px(Hardware.width))</scan:MaxWidth><scan:MinHeight>\(px(Hardware.minimum))</scan:MinHeight><scan:MaxHeight>\(px(maxHeight))</scan:MaxHeight><scan:MaxScanRegions>1</scan:MaxScanRegions><scan:SettingProfiles><scan:SettingProfile><scan:ColorModes><scan:ColorMode>Grayscale8</scan:ColorMode><scan:ColorMode>RGB24</scan:ColorMode></scan:ColorModes><scan:DocumentFormats><pwg:DocumentFormat>image/jpeg</pwg:DocumentFormat><scan:DocumentFormatExt>image/jpeg</scan:DocumentFormatExt></scan:DocumentFormats><scan:SupportedResolutions><scan:DiscreteResolutions>\(resolutions)</scan:DiscreteResolutions></scan:SupportedResolutions></scan:SettingProfile></scan:SettingProfiles><scan:SupportedIntents><scan:Intent>Document</scan:Intent><scan:Intent>Photo</scan:Intent></scan:SupportedIntents><scan:MaxOpticalXResolution>\(dpis.last!)</scan:MaxOpticalXResolution><scan:MaxOpticalYResolution>\(dpis.last!)</scan:MaxOpticalYResolution></scan:\(tag)>
            """
        }
        return Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <scan:ScannerCapabilities \(namespaces)><pwg:Version>2.63</pwg:Version><pwg:MakeAndModel>\(escapeXML(name))</pwg:MakeAndModel><scan:UUID>\(escapeXML(uuid))</scan:UUID><scan:Platen>\(caps("PlatenInputCaps", Hardware.platenHeight, Hardware.platenDPI))</scan:Platen><scan:Adf>\(caps("AdfSimplexInputCaps", Hardware.feederHeight, Hardware.feederDPI))<scan:FeederCapacity>50</scan:FeederCapacity><scan:AdfOptions><scan:AdfOption>DetectPaperLoaded</scan:AdfOption></scan:AdfOptions></scan:Adf></scan:ScannerCapabilities>
        """.utf8)
    }

    struct JobInfo { var path: String, state: String, reason: String, pages: Int }

    static func status(busy: Bool, paperInFeeder: Bool, job: JobInfo?) -> Data {
        let jobs = job.map { j in
            let toTransfer = j.state == "Processing" ? 1 : 0
            return "<scan:Jobs><scan:JobInfo><pwg:JobUri>\(j.path)</pwg:JobUri><pwg:JobUuid>\(j.path.split(separator: "/").last ?? "")</pwg:JobUuid><scan:Age>0</scan:Age><pwg:ImagesCompleted>\(j.pages)</pwg:ImagesCompleted><pwg:ImagesToTransfer>\(toTransfer)</pwg:ImagesToTransfer><pwg:JobState>\(j.state)</pwg:JobState><pwg:JobStateReasons><pwg:JobStateReason>\(j.reason)</pwg:JobStateReason></pwg:JobStateReasons></scan:JobInfo></scan:Jobs>"
        } ?? ""
        return Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <scan:ScannerStatus \(namespaces)><pwg:Version>2.63</pwg:Version><pwg:State>\(busy ? "Processing" : "Idle")</pwg:State><scan:AdfState>\(paperInFeeder ? "ScannerAdfLoaded" : "ScannerAdfEmpty")</scan:AdfState>\(jobs)</scan:ScannerStatus>
        """.utf8)
    }
}
