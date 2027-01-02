import Foundation
import Security

/// A Canon camera on the same Wi-Fi, through Canon's Camera Control API (CCAPI).
/// See docs/canon-wifi.md for switching that on in the camera.
///
/// Found out with an EOS R3: asking for part of a file gets the wrong bytes, and
/// cutting a download short can leave the camera stuck until it's restarted. So
/// files are always fetched whole, one request at a time.
public final class CanonCamera: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public let uuid: String
    let base: URL                     // http://192.168.1.2:8080/ccapi
    private(set) var model: String
    private(set) var serial = ""
    private(set) var cards: [CardInfo] = []
    private(set) var needsPassword = false
    private var infos: [String: PhoneFile] = [:]      // each file's size and date, which are slow to ask for
    private var contentsPath: String?
    private var login: (user: String, password: String)?

    private let oneAtATime = NSRecursiveLock()
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30              // without a single byte
        c.timeoutIntervalForResource = 6 * 3600
        c.httpMaximumConnectionsPerHost = 1
        c.connectionProxyDictionary = [:]
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    init(uuid: String, base: URL, model: String) {
        self.uuid = uuid; self.base = base; self.model = model
        super.init()
        login = uuid == "demo" ? nil : Keychain.login(uuid)
    }

    func setLogin(_ user: String, _ password: String) {
        login = (user, password)
        if uuid != "demo" { Keychain.save(uuid, user, password) }
        session.reset {}                              // forget the old one
    }

    var info: PhoneInfo {
        // Until it's said its serial number, it can't be told from another R3.
        var p = PhoneInfo(id: Cameras.id(model: model, serial: serial), name: model, kind: "camera", byCable: false, nameKnown: contentsPath != nil)
        p.cards = cards
        p.canon = uuid
        p.needsPassword = needsPassword
        return p
    }

    // MARK: Asking the camera

    private final class Transfer {
        var status = 0, error: Error?, pieceError: Error?
        var piece: (Data) throws -> Void = { _ in }
        let done = DispatchSemaphore(value: 0)
    }
    private var current: Transfer?

    /// Blocks until the whole answer has arrived.
    private func fetch(_ path: String, query: String? = nil, method: String = "GET", timeout: TimeInterval? = nil, _ piece: @escaping (Data) throws -> Void) throws {
        oneAtATime.lock()
        defer { oneAtATime.unlock() }
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.path = path
        c.query = query
        var request = URLRequest(url: c.url!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        for attempt in 0..<6 {
            let t = Transfer()
            t.piece = piece
            current = t
            session.dataTask(with: request).resume()
            t.done.wait()
            current = nil
            if let e = t.pieceError { throw e }
            switch t.status {
            case 200 where t.error == nil: needsPassword = false; return
            case 401: needsPassword = true; throw PhoneError.failed("The camera wants a user name and password.")
            case 404: throw PhoneError.notFound((path as NSString).lastPathComponent)
            case 503 where attempt < 5: Thread.sleep(forTimeInterval: 1)        // busy taking a photo
            default: throw t.error == nil && t.status != 0 ? PhoneError.failed("the camera replied with error \(t.status)") : Self.silent
            }
        }
    }

    static let silent = PhoneError.failed("The camera stopped answering. Turn it off and on, then choose Connect in its Camera Control API menu.")

    private func json(_ path: String, query: String? = nil, timeout: TimeInterval? = nil) throws -> [String: Any] {
        var d = Data()
        try fetch(path, query: query, timeout: timeout) { d.append($0) }
        guard let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw PhoneError.failed("the camera sent something unreadable") }
        return j
    }

    public func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        current?.status = (r as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(.allow)
    }
    public func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive d: Data) {
        guard let t = current, t.status == 200, t.pieceError == nil else { return }
        do { try t.piece(d) } catch { t.pieceError = error; dataTask.cancel() }
    }
    public func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) {
        current?.error = e
        current?.done.signal()
    }
    /// Only ever answers a digest challenge, which doesn't reveal the password.
    public func urlSession(_ s: URLSession, task: URLSessionTask, didReceive c: URLAuthenticationChallenge,
                           completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard c.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPDigest, c.protectionSpace.host == base.host,
              c.previousFailureCount == 0, let login else { return completionHandler(.rejectProtectionSpace, nil) }
        completionHandler(.useCredential, URLCredential(user: login.user, password: login.password, persistence: .forSession))
    }
    /// A camera has no reason to send us anywhere else.
    public func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    // MARK: What's on it

    private func paths(_ j: [String: Any]) -> [String] {
        ((j["path"] ?? j["url"]) as? [String] ?? []).map { p in p.hasPrefix("http") ? URL(string: p)?.path ?? p : p }
    }

    /// The newest version of a function that this camera has.
    private func path(ending end: String) throws -> String {
        let all = try json(base.path, timeout: 10)
        for v in all.keys.sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending }) {
            for f in all[v] as? [[String: Any]] ?? [] {
                guard let p = (f["path"] ?? f["url"]) as? String, p.hasSuffix(end), f["get"] as? Bool != false else { continue }
                return p.hasPrefix("http") ? URL(string: p)?.path ?? p : p
            }
        }
        throw PhoneError.failed("this camera can't list its cards over Wi-Fi")
    }

    /// Looks at which cards are in. Leaves `cards` empty if it can't.
    func refresh() throws {
        oneAtATime.lock()
        defer { oneAtATime.unlock() }
        if contentsPath == nil {
            let d = try json(path(ending: "/deviceinformation"), timeout: 10)
            model = d["productname"] as? String ?? model
            serial = d["serialnumber"] as? String ?? ""
            contentsPath = try path(ending: "/contents")
            storagePath = try path(ending: "/devicestatus/storage")
        }
        let list = try json(storagePath, timeout: 10)["storagelist"] as? [[String: Any]] ?? []
        refreshed = Date()
        states = [:]
        cards = list.compactMap { s in
            guard let name = s["name"] as? String, let n = (s["contentsnumber"] as? NSNumber)?.intValue, let contentsPath else { return nil }
            states[name] = "\(n) \(s["spacesize"] ?? "")"
            // Once anything's been deleted, a new photo could have an old one's name.
            let free = (s["spacesize"] as? NSNumber)?.int64Value ?? .max
            if free > room[name] ?? .max || n < counts[name] ?? 0 { infos = [:] }
            room[name] = free; counts[name] = n
            var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
            c.path = contentsPath + "/" + name
            return CardInfo(id: uuid + "/" + name, root: c.url!, volume: name, type: Self.type(name), photos: n)
        }
    }
    private(set) var refreshed = Date.distantPast
    private var storagePath = ""
    private var room: [String: Int64] = [:]
    private var counts: [String: Int] = [:]
    private var states: [String: String] = [:]        // changes whenever the card does

    static func type(_ name: String) -> String {
        ["cfex": "CFexpress", "cf": "CompactFlash", "sd": "SD"][name] ?? name.replacing(#/^card(\d)$/#) { "Card \($0.1)" }
    }

    func version(_ card: CardInfo) throws -> String { try refresh(); return states[card.volume] ?? "-" }

    func list(_ path: String) throws -> [String] {
        if path.components(separatedBy: "/").count == 5 { return try paths(json(path)).map { ($0 as NSString).lastPathComponent } }   // a card
        let pages = (try json(path, query: "kind=number")["pagenumber"] as? NSNumber)?.intValue ?? 1
        var out: [String] = []
        for p in 1...max(1, pages) { out += try paths(json(path, query: "page=\(p)")).map { ($0 as NSString).lastPathComponent } }
        return out
    }

    func item(_ path: String, as name: String, fresh: Bool) throws -> PhoneFile {
        if !fresh, let f = infos[path] { return f }
        let j = try json(path, query: "kind=info")
        guard let size = (j["filesize"] as? NSNumber)?.int64Value else { throw PhoneError.failed("the camera didn't say how big it is") }
        let date = (j["lastmodifieddate"] as? String).flatMap(Self.date)
        let f = PhoneFile(path: name, size: size, created: date, modified: date)
        infos[path] = f
        return f
    }

    /// The camera labels its own local time as GMT.
    static func date(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f.date(from: s)
    }

    func isProtected(_ path: String) throws -> Bool { try json(path, query: "kind=info")["protect"] as? String != "disable" }

    /// Deletes one file, if it's still exactly `f` and isn't protected. Returns
    /// false if it was left alone.
    func delete(_ path: String, _ f: PhoneFile) throws -> Bool {
        oneAtATime.lock()
        defer { oneAtATime.unlock() }
        // Deleting a folder would delete everything in it, so be sure this is
        // card/folder/file.
        guard let contentsPath, path.hasPrefix(contentsPath + "/") else { return false }
        let parts = path.dropFirst(contentsPath.count + 1).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }), parts[2].contains(".") else { return false }
        do {
            let j = try json(path, query: "kind=info")
            guard j["protect"] as? String == "disable", (j["filesize"] as? NSNumber)?.int64Value == f.size,
                  (j["lastmodifieddate"] as? String).flatMap(Self.date) == f.modified else { return false }
            infos[path] = nil
            try fetch(path, method: "DELETE") { _ in }
        } catch PhoneError.notFound {}           // a voice memo can go with its photo
        return true
    }

    func forgetFiles() { oneAtATime.lock(); infos = [:]; oneAtATime.unlock() }
    func read(_ path: String, _ piece: @escaping (Data) throws -> Void) throws {
        let start = Date()
        var bytes = 0
        do { try fetch(path) { bytes += $0.count; try piece($0) } } catch { speed = nil; throw error }
        speed = Double(bytes) / max(0.001, Date().timeIntervalSince(start))
    }
    /// Bytes a second for the last file, or nil if that failed or there hasn't been one.
    private(set) var speed: Double?
    func answers() -> Bool { (try? json(base.path, timeout: 8)) != nil }
}

/// One card in a Canon camera on Wi-Fi.
public final class CanonSource: PhoneSource {
    public let id: String
    public let name: String
    public var kind: String { "camera" }
    public var finishesFiles: Bool { true }
    /// A download can't be picked up partway through, so on slow Wi-Fi a long video might
    /// never finish. Files over 1 GB are only copied if they should take under an hour.
    public var sizeLimit: Int64? { max(alwaysCopied, Int64((camera.speed ?? 0) * patience)) }
    var alwaysCopied: Int64 = 1_000_000_000
    var patience: Double = 3600
    var sample: ClosedRange<Int64> = 5_000_000...100_000_000

    /// Times one photo, if nothing's been copied yet to go by.
    public func checkSpeed(_ files: [PhoneFile]) {
        guard camera.speed == nil, let f = files.filter({ sample.contains($0.size) }).min(by: { $0.size < $1.size }) else { return }
        try? read(f.path) { _ in }
    }
    private let camera: CanonCamera
    private let card: CardInfo
    private var seen = Set<String>()

    init(_ card: CardInfo, camera: CanonCamera, info: PhoneInfo) {
        self.card = card; self.camera = camera
        id = info.id; name = info.name
    }

    /// Cards call it DCIM/100EOSR3/…; the camera calls it …/contents/cfex/100EOSR3/…
    private func real(_ path: String) throws -> String {
        guard path == "DCIM" || path.hasPrefix("DCIM/") else { throw PhoneError.notFound(path) }
        return card.root.path + path.dropFirst(4)
    }
    public func list(_ folder: String) throws -> [String] { try camera.list(real(folder)) }
    public func item(_ path: String) throws -> PhoneItem {
        // The first look can use what it said before. Later ones, around copying, can't.
        .file(try camera.item(real(path), as: path, fresh: !seen.insert(path).inserted))
    }
    public func read(_ path: String, _ piece: (UnsafeRawBufferPointer) throws -> Void) throws {
        try withoutActuallyEscaping(piece) { piece in try camera.read(real(path)) { try $0.withUnsafeBytes(piece) } }
    }
    public func isProtected(_ path: String) throws -> Bool { try camera.isProtected(real(path)) }
    public func isConnected() -> Bool { camera.answers() }
    public func version() throws -> String? { try camera.version(card) }
    public func library() throws -> [String]? {
        try list("DCIM").sorted().flatMap { folder in
            var stems = Set<String>()
            return try list("DCIM/" + folder).sorted().filter { stems.insert(Filing.baseStem($0).lowercased()).inserted }.map { "DCIM/\(folder)/\($0)" }
        }
    }
}

/// Deletes files from a card in a camera on Wi-Fi. The importer has already proved
/// each one has an identical copy.
struct CanonDeleter: PhotoDeleter {
    let card: CardInfo
    let camera: CanonCamera

    func delete(_ files: [PhoneFile], done: @escaping (Int) throws -> Void) throws {
        var kept = 0
        for (i, f) in files.enumerated() where f.path.hasPrefix("DCIM/") {
            try done(i)
            if try !camera.delete(card.root.path + f.path.dropFirst(4), f) { kept += 1 }
        }
        if kept > 0 { throw PhoneError.failed("They may be protected in the camera, or have changed.") }
    }
}

/// Finds Canon cameras on the network.
public final class CanonWiFi: @unchecked Sendable {
    public static let shared = CanonWiFi()
    private let lock = NSLock()
    private var found: [String: (camera: CanonCamera, missed: Int)] = [:]

    /// The address of each camera's description, from before. Searching often misses
    /// cameras, as Wi-Fi loses messages sent to everyone, so these are tried directly.
    public var addresses: [String] = []

    public func available() -> [PhoneInfo] { lock.withLock { found.values.map(\.camera.info) }.sorted { $0.name < $1.name } }
    func camera(_ uuid: String) -> CanonCamera? { lock.withLock { found[uuid]?.camera } }

    public func setLogin(_ uuid: String, user: String, password: String) {
        guard let c = camera(uuid) else { return }
        c.setLogin(user, password)
        try? c.refresh()
    }

    public func source(_ card: CardInfo, in p: PhoneInfo, fresh: Bool) throws -> PhoneSource {
        guard let c = p.canon.flatMap(camera) else { throw PhoneError.disconnected }
        if fresh { c.forgetFiles() }
        return CanonSource(card, camera: c, info: p)
    }

    func deleter(_ card: CardInfo, in p: PhoneInfo) throws -> PhotoDeleter {
        guard let c = p.canon.flatMap(camera) else { throw PhoneError.disconnected }
        return CanonDeleter(card: card, camera: c)
    }

    /// Takes about 3 seconds. A camera that misses 2 in a row has gone.
    public func search() {
        // A camera that's been here before is usually still at the same address.
        for loc in addresses.compactMap(URL.init(string:)) where !hosts.contains(loc.host ?? "") { meet(loc) }
        var heard: [String: URL] = [:]
        for (sender, text) in Self.ask(addresses.compactMap { URL(string: $0)?.host }) {
            guard text.contains("Canon"), let loc = Self.header("location", text).flatMap(URL.init(string:)), loc.host == sender,
                  let uuid = Self.header("usn", text)?.firstMatch(of: #/uuid:([0-9A-Za-z-]+)/#).map({ String($0.1) }) else { continue }
            heard[uuid] = loc
        }
        for (uuid, loc) in heard {
            if let old = camera(uuid), old.base.host == loc.host {
                lock.withLock { found[uuid]?.missed = 0 }
                if !old.needsPassword && Date().timeIntervalSince(old.refreshed) > (old.cards.isEmpty ? 5 : 60) { try? old.refresh() }
                continue
            }
            meet(loc)
        }
        // Not hearing from one may only mean a message got lost, so ask it directly.
        for (uuid, host) in lock.withLock({ found.mapValues(\.camera.base.host) }) where heard[uuid] == nil {
            let here = addresses.compactMap(URL.init(string:)).first { $0.host == host }.flatMap(Self.description).flatMap(Self.uuid) == uuid
            lock.withLock {
                let missed = here ? 0 : (found[uuid]?.missed ?? 0) + 1
                if missed >= 2 { found[uuid] = nil } else { found[uuid]?.missed = missed }
            }
        }
    }

    private var hosts: Set<String> { lock.withLock { Set(found.values.compactMap(\.camera.base.host)) } }

    /// Adds the camera at this address, if there is one.
    private func meet(_ loc: URL) {
        guard let host = loc.host, let d = Self.description(loc), let uuid = Self.uuid(from: d),
              let c = Self.camera(from: d, uuid: uuid, host: host) else { return }
        try? c.refresh()
        lock.withLock { found[uuid] = (c, 0) }
        addresses = Array(([loc.absoluteString] + addresses.filter { URL(string: $0)?.host != host }).prefix(4))
    }

    static func uuid(from xml: String) -> String? { xml.firstMatch(of: #/<UDN>\s*uuid:([0-9A-Za-z-]+)/#).map { String($0.1) } }

    /// Developer check: a pretend camera at a known address.
    public func add(_ base: URL, uuid: String = "demo") {
        let c = CanonCamera(uuid: uuid, base: base, model: "Canon EOS R3")
        try? c.refresh()
        lock.withLock { found[uuid] = (c, 0) }
    }

    static func camera(from xml: String, uuid: String, host: String) -> CanonCamera? {
        guard let m = xml.firstMatch(of: #/http:\/\/[^<\s]*\/ccapi/#), let base = URL(string: String(m.0)), base.host == host else { return nil }
        let model = xml.firstMatch(of: #/<modelName>([^<]*)</#).map { String($0.1) } ?? "Canon camera"
        return CanonCamera(uuid: uuid, base: base, model: model)
    }

    static func header(_ name: String, _ text: String) -> String? {
        text.split(whereSeparator: \.isNewline).first { $0.lowercased().hasPrefix(name + ":") }.map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
    }

    private static func description(_ u: URL) -> String? {
        var out: String?
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)) { d, _, _ in
            out = d.map { String(decoding: $0, as: UTF8.self) }
            done.signal()
        }.resume()
        done.wait()
        return out
    }

    /// Asks everything on the network who it is (SSDP), and returns who answered.
    private static func ask(_ addresses: [String]) -> [(String, String)] {
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        guard s >= 0 else { return [] }
        defer { close(s) }
        var wait = timeval(tv_sec: 0, tv_usec: 300_000), ttl: UInt8 = 2
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1)
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); to.sin_family = sa_family_t(AF_INET)
        to.sin_port = UInt16(1900).bigEndian; to.sin_addr.s_addr = inet_addr("239.255.255.250")
        let text = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: ssdp:all\r\n\r\n"
        func send() {
            for address in ["239.255.255.250"] + addresses {
            to.sin_addr.s_addr = inet_addr(address)
            _ = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { a in
                text.withCString { sendto(s, $0, strlen($0), 0, a, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
            }
        }
        var out: [(String, String)] = [], buffer = [UInt8](repeating: 0, count: 4096)
        let start = Date()
        var sent = 0
        while Date().timeIntervalSince(start) < 3 {
            if sent < 3 && Date().timeIntervalSince(start) >= Double(sent) * 0.7 { sent += 1; send() }
            var from = sockaddr_in(), len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(s, &buffer, buffer.count, 0, $0, &len) } }
            if n > 0 { out.append((String(cString: inet_ntoa(from.sin_addr)), String(decoding: buffer[..<n], as: UTF8.self))) }
        }
        return out
    }
}

/// Camera passwords are kept in the Mac's keychain.
enum Keychain {
    private static func query(_ id: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "Photo Import camera", kSecAttrAccount: id]
    }
    static func login(_ id: String) -> (String, String)? {
        var q = query(id), out: CFTypeRef?
        q[kSecReturnData] = true
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
              let a = try? JSONDecoder().decode([String].self, from: d), a.count == 2 else { return nil }
        return (a[0], a[1])
    }
    static func save(_ id: String, _ user: String, _ password: String) {
        guard let d = try? JSONEncoder().encode([user, password]) else { return }
        if SecItemUpdate(query(id) as CFDictionary, [kSecValueData: d] as CFDictionary) == errSecItemNotFound {
            SecItemAdd(query(id).merging([kSecValueData: d]) { $1 } as CFDictionary, nil)
        }
    }
}
