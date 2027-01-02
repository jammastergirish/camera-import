import Foundation

/// A phone this Mac can reach, by cable or Wi-Fi.
public struct PhoneInfo: Identifiable, Hashable, Sendable {
    public let id: String            // the phone's UDID
    public let name: String
    public let kind: String          // "iPhone" or "iPad"
    public let byCable: Bool
    /// For a camera, its cards. Empty for a phone.
    public var cards: [CardInfo] = []
    /// For a camera on Wi-Fi: which one, and whether it wants a password.
    public var canon: String?
    public var needsPassword = false
    public var isCamera: Bool { id.hasPrefix(Cameras.idPrefix) }
    public let nameKnown: Bool       // false if it hasn't said what it's called yet

    public init(id: String, name: String, kind: String = "iPhone", byCable: Bool, nameKnown: Bool = true) {
        self.nameKnown = nameKnown
        self.id = id
        self.kind = kind
        self.name = name
        self.byCable = byCable
    }
}

/// Reads an iPhone's own files over AFC, the file service Finder uses to talk
/// to iPhones. Image Capture and Photos go through a layer that can convert
/// HEIC to JPEG and leave files out; AFC hands over the files as stored.
///
/// macOS has AFC built in, but in a framework Apple doesn't document
/// (MobileDevice), so the functions are looked up by name at run time.
public final class AFCPhone: PhoneSource {
    public let id: String
    public let name: String
    private let device: AnyObject
    private let service: UnsafeMutableRawPointer
    private let afc: UnsafeMutableRawPointer
    private let lock = NSLock()

    // MARK: Finding phones

    /// Every phone or iPad reachable right now. One that is connected both by
    /// cable and by Wi-Fi is listed once, as by cable.
    public static func available() -> [PhoneInfo] {
        guard let md = MobileDevice.shared else { return [] }
        var found: [String: PhoneInfo] = [:]
        for d in devices(md) {
            guard let udid = md.copyIdentifier(d)?.takeRetainedValue() as String? else { continue }
            let cable = md.interfaceType(d) == 1
            if let old = found[udid], old.byCable || !cable { continue }
            let known = describe(md, d)
            found[udid] = PhoneInfo(id: udid, name: known?.name ?? "iPhone", kind: known?.kind ?? "iPhone",
                                    byCable: cable, nameKnown: known != nil)
        }
        return found.values.sorted { $0.name < $1.name }
    }

    private static func devices(_ md: MobileDevice) -> [AnyObject] {
        (md.deviceList()?.takeRetainedValue() as [AnyObject]?) ?? []
    }

    private static var names: [String: (name: String, kind: String)] = [:]
    private static let namesLock = NSLock()

    /// The device's name and whether it's an iPhone or iPad, asked for once
    /// and remembered.
    private static func describe(_ md: MobileDevice, _ d: AnyObject) -> (name: String, kind: String)? {
        guard let udid = md.copyIdentifier(d)?.takeRetainedValue() as String? else { return nil }
        namesLock.lock(); defer { namesLock.unlock() }
        if let n = names[udid] { return n }
        guard md.connect(d) == 0 else { return nil }
        defer { _ = md.disconnect(d) }
        let value = { (key: String) in md.copyValue(d, nil, key as CFString)?.takeRetainedValue() as? String }
        guard let name = value("DeviceName") else { return nil }
        let n = (name, value("DeviceClass") ?? "iPhone")
        names[udid] = n
        return n
    }

    // MARK: Opening one

    public init(_ info: PhoneInfo) throws {
        guard let md = MobileDevice.shared else {
            throw PhoneError.failed("This version of macOS doesn't offer the file service this app needs.")
        }
        let matches = Self.devices(md).filter { md.copyIdentifier($0)?.takeRetainedValue() as String? == info.id }
        guard let d = matches.first(where: { md.interfaceType($0) == 1 }) ?? matches.first else {
            throw PhoneError.disconnected
        }
        try Self.check(md.connect(d))
        defer { _ = md.disconnect(d) }
        if md.isPaired(d) == 0 {
            _ = md.pair(d)                     // makes the phone show "Trust This Computer?"
            throw PhoneError.notTrusted
        }
        try Self.check(md.validatePairing(d))
        try Self.check(md.startSession(d))
        defer { _ = md.stopSession(d) }
        var svc: UnsafeMutableRawPointer?
        try Self.check(md.startService(d, "com.apple.afc" as CFString, nil, &svc))
        guard let svc, let conn = md.afcCreate(nil, md.serviceSocket(svc), 0, nil, nil) else {
            throw PhoneError.failed("The phone wouldn't start its file service.")
        }
        if let secure = md.serviceSecureContext(svc) { _ = md.afcSetSecureContext(conn, secure) }
        _ = md.afcSetTimeout(conn, 60)
        device = d
        service = svc
        afc = conn
        id = info.id
        name = info.name
    }

    deinit {
        guard let md = MobileDevice.shared else { return }
        _ = md.afcClose(afc)
        _ = md.serviceInvalidate(service)
        // Ours to release, and its socket stays open until it is.
        Unmanaged<AnyObject>.fromOpaque(service).release()
    }

    private static func check(_ code: Int32) throws {
        guard code != 0 else { return }
        switch UInt32(bitPattern: code) {
        case 0xE800001A, 0xE80000E2: throw PhoneError.locked
        case 0xE8000025, 0xE8000096, 0xE800001C: throw PhoneError.notTrusted
        case 0xE8000065: throw PhoneError.failed("The phone isn't answering. Wake and unlock it, or plug in a cable, then try again.")
        default:
            let hex = String(format: "%08X", UInt32(bitPattern: code))
            throw PhoneError.failed("Couldn't open the phone (error \(hex)). Unlock it, tap Trust if it asks, and try again.")
        }
    }

    // MARK: Files

    private func fail(_ code: Int32, _ path: String) -> PhoneError {
        let u = UInt32(bitPattern: code)
        // The framework has used both plain AFC codes and 0xE8004xxx ones.
        switch u & 0xFFFF_F000 == 0xE800_4000 ? u & 0xFFF : u {
        case 8: return .notFound(path)
        case 10: return .refused(path)
        case 11, 19, 20, 30: return .disconnected
        default: return .failed("the phone reported error \(String(u, radix: 16)) for \(path)")
        }
    }

    public func list(_ folder: String) throws -> [String] {
        lock.lock(); defer { lock.unlock() }
        let md = MobileDevice.shared!
        var dir: UnsafeMutableRawPointer?
        let opened = md.dirOpen(afc, "/" + folder, &dir)
        guard opened == 0, let dir else { throw fail(opened, folder) }
        defer { _ = md.dirClose(afc, dir) }
        var out: [String] = []
        while true {
            var c: UnsafeMutablePointer<CChar>?
            let r = md.dirRead(afc, dir, &c)
            guard r == 0 else { throw fail(r, folder) }   // never pass off half a list as the whole
            guard let c else { return out }
            let s = String(cString: c)
            if s != "." && s != ".." { out.append(s) }
        }
    }

    public func item(_ path: String) throws -> PhoneItem {
        lock.lock(); defer { lock.unlock() }
        let md = MobileDevice.shared!
        var info: UnsafeMutableRawPointer?
        let opened = md.infoOpen(afc, "/" + path, &info)
        guard opened == 0, let info else { throw fail(opened, path) }
        defer { _ = md.keyValueClose(info) }
        var v: [String: String] = [:]
        while true {
            var k: UnsafeMutablePointer<CChar>?, val: UnsafeMutablePointer<CChar>?
            guard md.keyValueRead(info, &k, &val) == 0, let k, let val else { break }
            v[String(cString: k)] = String(cString: val)
        }
        switch v["st_ifmt"] {
        case "S_IFDIR": return .folder
        case "S_IFREG":
            guard let size = v["st_size"].flatMap(Int64.init) else {
                throw PhoneError.failed("the phone didn't give a size for \(path)")
            }
            return .file(PhoneFile(path: path, size: size, created: Self.date(v["st_birthtime"]), modified: Self.date(v["st_mtime"])))
        case nil: throw PhoneError.failed("the phone didn't describe \(path)")
        default: return .other
        }
    }

    /// AFC gives times in nanoseconds since 1970.
    private static func date(_ s: String?) -> Date? {
        guard let s, let ns = Double(s), ns > 0 else { return nil }
        return Date(timeIntervalSince1970: ns / 1e9)
    }

    public func read(_ path: String, _ piece: (UnsafeRawBufferPointer) throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        let md = MobileDevice.shared!
        var ref: UInt64 = 0
        let opened = md.fileOpen(afc, "/" + path, 1, &ref)      // 1 = read only
        guard opened == 0 else { throw fail(opened, path) }
        defer { _ = md.fileClose(afc, ref) }
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buf.deallocate() }
        while true {
            var n = buf.count
            let r = md.fileRead(afc, ref, buf.baseAddress!, &n)
            guard r == 0 else { throw fail(r, path) }
            if n == 0 { return }
            try piece(UnsafeRawBufferPointer(rebasing: buf[0..<n]))
        }
    }

    public func isConnected() -> Bool { (try? list("DCIM")) != nil }
}

/// The handful of functions we need from macOS's MobileDevice framework.
private final class MobileDevice {
    typealias Ptr = UnsafeMutableRawPointer
    typealias CStr = UnsafeMutablePointer<CChar>
    typealias OnDevice = @convention(c) (AnyObject) -> Int32

    static let shared = MobileDevice()

    let deviceList: @convention(c) () -> Unmanaged<CFArray>?
    let copyIdentifier: @convention(c) (AnyObject) -> Unmanaged<CFString>?
    let copyValue: @convention(c) (AnyObject, CFString?, CFString) -> Unmanaged<CFTypeRef>?
    let interfaceType, connect, disconnect, isPaired, pair, validatePairing, startSession, stopSession: OnDevice
    let startService: @convention(c) (AnyObject, CFString, CFDictionary?, UnsafeMutablePointer<Ptr?>) -> Int32
    let serviceSocket: @convention(c) (Ptr) -> Int32
    let serviceSecureContext: @convention(c) (Ptr) -> Ptr?
    let serviceInvalidate: @convention(c) (Ptr) -> Int32
    let afcCreate: @convention(c) (CFAllocator?, Int32, UInt32, Ptr?, Ptr?) -> Ptr?
    let afcSetSecureContext: @convention(c) (Ptr, Ptr) -> Int32
    let afcSetTimeout: @convention(c) (Ptr, UInt32) -> Int32
    let afcClose: @convention(c) (Ptr) -> Int32
    let dirOpen: @convention(c) (Ptr, UnsafePointer<CChar>, UnsafeMutablePointer<Ptr?>) -> Int32
    let dirRead: @convention(c) (Ptr, Ptr, UnsafeMutablePointer<CStr?>) -> Int32
    let dirClose: @convention(c) (Ptr, Ptr) -> Int32
    let infoOpen: @convention(c) (Ptr, UnsafePointer<CChar>, UnsafeMutablePointer<Ptr?>) -> Int32
    let keyValueRead: @convention(c) (Ptr, UnsafeMutablePointer<CStr?>, UnsafeMutablePointer<CStr?>) -> Int32
    let keyValueClose: @convention(c) (Ptr) -> Int32
    let fileOpen: @convention(c) (Ptr, UnsafePointer<CChar>, UInt64, UnsafeMutablePointer<UInt64>) -> Int32
    let fileRead: @convention(c) (Ptr, UInt64, Ptr, UnsafeMutablePointer<Int>) -> Int32
    let fileClose: @convention(c) (Ptr, UInt64) -> Int32

    private init?() {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice", RTLD_NOW) else { return nil }
        func f<T>(_ name: String) -> T? { dlsym(h, name).map { unsafeBitCast($0, to: T.self) } }
        guard let a: @convention(c) () -> Unmanaged<CFArray>? = f("AMDCreateDeviceList"),
              let b: @convention(c) (AnyObject) -> Unmanaged<CFString>? = f("AMDeviceCopyDeviceIdentifier"),
              let c: @convention(c) (AnyObject, CFString?, CFString) -> Unmanaged<CFTypeRef>? = f("AMDeviceCopyValue"),
              let d1: OnDevice = f("AMDeviceGetInterfaceType"), let d2: OnDevice = f("AMDeviceConnect"),
              let d3: OnDevice = f("AMDeviceDisconnect"), let d4: OnDevice = f("AMDeviceIsPaired"),
              let d5: OnDevice = f("AMDevicePair"), let d6: OnDevice = f("AMDeviceValidatePairing"),
              let d7: OnDevice = f("AMDeviceStartSession"), let d8: OnDevice = f("AMDeviceStopSession"),
              let e: @convention(c) (AnyObject, CFString, CFDictionary?, UnsafeMutablePointer<Ptr?>) -> Int32 = f("AMDeviceSecureStartService"),
              let s1: @convention(c) (Ptr) -> Int32 = f("AMDServiceConnectionGetSocket"),
              let s2: @convention(c) (Ptr) -> Ptr? = f("AMDServiceConnectionGetSecureIOContext"),
              let s3: @convention(c) (Ptr) -> Int32 = f("AMDServiceConnectionInvalidate"),
              let g1: @convention(c) (CFAllocator?, Int32, UInt32, Ptr?, Ptr?) -> Ptr? = f("AFCConnectionCreate"),
              let g2: @convention(c) (Ptr, Ptr) -> Int32 = f("AFCConnectionSetSecureContext"),
              let g3: @convention(c) (Ptr, UInt32) -> Int32 = f("AFCConnectionSetIOTimeout"),
              let g4: @convention(c) (Ptr) -> Int32 = f("AFCConnectionClose"),
              let i1: @convention(c) (Ptr, UnsafePointer<CChar>, UnsafeMutablePointer<Ptr?>) -> Int32 = f("AFCDirectoryOpen"),
              let i2: @convention(c) (Ptr, Ptr, UnsafeMutablePointer<CStr?>) -> Int32 = f("AFCDirectoryRead"),
              let i3: @convention(c) (Ptr, Ptr) -> Int32 = f("AFCDirectoryClose"),
              let j1: @convention(c) (Ptr, UnsafePointer<CChar>, UnsafeMutablePointer<Ptr?>) -> Int32 = f("AFCFileInfoOpen"),
              let j2: @convention(c) (Ptr, UnsafeMutablePointer<CStr?>, UnsafeMutablePointer<CStr?>) -> Int32 = f("AFCKeyValueRead"),
              let j3: @convention(c) (Ptr) -> Int32 = f("AFCKeyValueClose"),
              let k1: @convention(c) (Ptr, UnsafePointer<CChar>, UInt64, UnsafeMutablePointer<UInt64>) -> Int32 = f("AFCFileRefOpen"),
              let k2: @convention(c) (Ptr, UInt64, Ptr, UnsafeMutablePointer<Int>) -> Int32 = f("AFCFileRefRead"),
              let k3: @convention(c) (Ptr, UInt64) -> Int32 = f("AFCFileRefClose")
        else { return nil }
        deviceList = a; copyIdentifier = b; copyValue = c
        interfaceType = d1; connect = d2; disconnect = d3; isPaired = d4; pair = d5
        validatePairing = d6; startSession = d7; stopSession = d8
        startService = e; serviceSocket = s1; serviceSecureContext = s2; serviceInvalidate = s3
        afcCreate = g1; afcSetSecureContext = g2; afcSetTimeout = g3; afcClose = g4
        dirOpen = i1; dirRead = i2; dirClose = i3
        infoOpen = j1; keyValueRead = j2; keyValueClose = j3
        fileOpen = k1; fileRead = k2; fileClose = k3
    }
}
