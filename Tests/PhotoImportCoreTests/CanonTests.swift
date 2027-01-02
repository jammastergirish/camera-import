import Foundation
import CryptoKit
import Testing
@testable import PhotoImportCore

/// A pretend Canon camera on this Mac, which answers like an EOS R3.
final class PretendCanon: @unchecked Sendable {
    var files: [String: Data] = [:]                   // "cfex/100EOSR3/053A0001.CR3"
    var password: String?
    var protected = Set<String>(), refuseDeletes = false
    var deletes: [String] = []
    var reads: [String] { requests.filter { $0.hasSuffix(".CR3") && !deletes.contains($0) } }      // whole files sent
    var busy = 0, short = false, requests: [String] = []
    private let s: Int32
    let base: URL

    init() {
        s = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in(), len = socklen_t(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let sock = s
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(sock, $0, len); listen(sock, 8); getsockname(sock, $0, &len) } }
        base = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: a.sin_port))/ccapi")!
        Thread { [weak self, s] in
            while true {
                let c = accept(s, nil, nil)
                guard c >= 0, let self else { return }
                self.answer(c)
                close(c)
            }
        }.start()
    }
    deinit { close(s) }

    private func answer(_ c: Int32) {
        var b = [UInt8](repeating: 0, count: 8192), text = ""
        while !text.contains("\r\n\r\n") { let n = recv(c, &b, b.count, 0); if n <= 0 { return }; text += String(decoding: b[..<n], as: UTF8.self) }
        let path = text.split(separator: " ")[1], method = text.split(separator: " ")[0]
        requests.append(String(path))
        var status = "200 OK", extra = "", body = Data()
        if let password, !accepts(text, String(path), password) {
            status = "401 Unauthorized"; extra = "WWW-Authenticate: Digest realm=\"cam\", nonce=\"abc\", qop=\"auth\", algorithm=MD5\r\n"
        } else if path.contains("/contents/") && busy > 0 { busy -= 1; status = "503 Service Unavailable" }
        else if method == "DELETE" {
            deletes.append(String(path))
            let k = String(path.dropFirst("/ccapi/ver110/contents/".count))
            if refuseDeletes { status = "400 Bad Request" } else if files[k] == nil { status = "404 Not Found" } else { files[k] = nil; body = Data("{}".utf8) }
        }
        else if let d = reply(String(path)) { body = d } else { status = "404 Not Found" }
        let cut = short && !path.contains("?") && path.hasSuffix(".CR3")
        var out = Data("HTTP/1.1 \(status)\r\n\(extra)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + (cut ? body.dropLast(10) : body)
        while !out.isEmpty { let n = out.withUnsafeBytes { send(c, $0.baseAddress, $0.count, 0) }; if n <= 0 { return }; out = Data(out.dropFirst(n)) }
    }

    private func accepts(_ text: String, _ path: String, _ password: String) -> Bool {
        guard let h = text.split(separator: "\r\n").first(where: { $0.hasPrefix("Authorization: Digest") }) else { return false }
        func v(_ k: String) -> String { h.firstMatch(of: try! Regex("[ ,]\(k)=\"?([^\",]*)")).map { String($0.output[1].substring!) } ?? "" }
        func md5(_ s: String) -> String { Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }
        return v("response") == md5([md5("me:cam:\(password)"), "abc", v("nc"), v("cnonce"), "auth", md5("\(text.split(separator: " ")[0]):\(path)")].joined(separator: ":"))
    }

    private func reply(_ path: String) -> Data? {
        let c = "/ccapi/ver110/contents", bits = path.components(separatedBy: "?"), p = bits[0], q = bits.count > 1 ? bits[1] : ""
        func json(_ o: Any) -> Data { try! JSONSerialization.data(withJSONObject: o) }
        switch p {
        case "/ccapi": return json(["ver100": [["path": "/ccapi/ver100/deviceinformation", "get": true], ["path": "/ccapi/ver100/contents", "get": true]],
                                    "ver110": [["path": c, "get": true], ["path": "/ccapi/ver110/devicestatus/storage", "get": true]]])
        case "/ccapi/ver100/deviceinformation": return json(["productname": "Canon EOS R3", "serialnumber": "0012"])
        case "/ccapi/ver110/devicestatus/storage":
            return json(["storagelist": ["cfex", "sd"].map { n in ["name": n, "contentsnumber": files.keys.filter { $0.hasPrefix(n) }.count, "spacesize": 1000 - files.filter { $0.key.hasPrefix(n) }.values.map(\.count).reduce(0, +)] as [String: Any] }])
        default: break
        }
        guard p.hasPrefix(c + "/") else { return nil }
        let rest = String(p.dropFirst(c.count + 1)), inside = files.keys.filter { $0.hasPrefix(rest + "/") }.sorted()
        if let d = files[rest] {
            return q == "kind=info" ? json(["filesize": d.count, "protect": protected.contains(rest) ? "enable" : "disable", "lastmodifieddate": "Fri, 01 Jan 2027 09:30:0\(d.count % 10) GMT"]) : d
        }
        if !rest.contains("/") { return json(["path": Set(inside.map { c + "/" + $0.split(separator: "/").prefix(2).joined(separator: "/") }).sorted()]) }
        if q == "kind=number" { return json(["contentsnumber": inside.count, "pagenumber": (inside.count + 1) / 2]) }      // 2 to a page
        guard let n = Int(q.dropFirst("page=".count)) else { return nil }
        return json(["path": inside.dropFirst((n - 1) * 2).prefix(2).map { c + "/" + $0 }])
    }
}

@Suite struct CanonTests {
    private func camera() throws -> (PretendCanon, CanonCamera, URL) {
        let p = PretendCanon()
        for n in 1...5 { p.files["cfex/100EOSR3/053A000\(n).CR3"] = Data((0..<(90_000 + n)).map { _ in UInt8.random(in: 0...255) }) }
        p.files["cfex/100EOSR3/053A0002.WAV"] = Data("voice".utf8)
        p.files["sd/100EOSR3/053A0009.CR3"] = Data("backup".utf8)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("canon-" + UUID().uuidString)
        return (p, CanonCamera(uuid: "demo", base: p.base, model: "Canon"), dir)
    }
    private func run(_ c: CanonCamera, _ dir: URL, card: String = "cfex", delete: Bool = false) throws -> ImportResult {
        let i = c.info, card = try #require(i.cards.first { $0.volume == card })
        return try Importer(phone: CanonSource(card, camera: c, info: i), folder: dir.appendingPathComponent("in"), dataFolder: dir.appendingPathComponent("data"),
                            deleter: delete ? CanonDeleter(card: card, camera: c) : nil).run()
    }

    @Test func copiesThenDeletesWithoutReadingTwice() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        p.password = "right"; c.setLogin("me", "right"); try c.refresh()
        p.protected = ["cfex/100EOSR3/053A0003.CR3"]
        let r = try run(c, dir, delete: true)
        #expect(r.copied == 6); #expect(r.deleted == 4); #expect(r.deleteNote?.contains("protected") == true, "\(r.deleteNote ?? "")")
        #expect(p.files.keys.sorted() == ["cfex/100EOSR3/053A0003.CR3", "sd/100EOSR3/053A0009.CR3"], "kept the protected photo and the other card")
        #expect(!p.deletes.contains { $0.contains("0003") }, "never even asked")
        #expect(p.requests.filter { $0.hasSuffix("053A0001.CR3") }.count <= 4, "\(p.requests.filter { $0.hasSuffix("053A0001.CR3") })")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("in").path).filter { !$0.hasPrefix(".") }.count == 6)
    }

    @Test func deletesEarlierPhotosWithoutReadingThemAgain() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        try c.refresh(); _ = try run(c, dir)
        #expect(p.deletes.isEmpty, "only copied")
        // The dates of one don't match, so it's read again, and turns out to be a different photo.
        // The Mac's copy of another has gone, and another has changed.
        let k = "cfex/100EOSR3/053A0001.CR3"; p.files[k]![500] ^= 1
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.appendingPathComponent("in/053A0001.CR3").path)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("in/053A0004.CR3"))
        var d = try Data(contentsOf: dir.appendingPathComponent("in/053A0005.CR3")); d[9] ^= 1; try d.write(to: dir.appendingPathComponent("in/053A0005.CR3"))
        p.requests = []
        p.protected = ["cfex/100EOSR3/053A0002.WAV"]
        let first = try run(c, dir, delete: true)
        #expect(!p.requests.contains { $0.hasSuffix("053A0002.CR3") }, "a protected photo isn't read again")
        #expect(p.files["cfex/100EOSR3/053A0002.CR3"] != nil, "part of it is protected, so all of it stays")
        #expect(first.deleteNote?.contains("1 is protected") == true, "\(first.deleteNote ?? "")")
        #expect(!p.reads.contains { $0.hasSuffix("053A0003.CR3") }); #expect(p.files["cfex/100EOSR3/053A0003.CR3"] == nil, "deleted without reading it again")
        #expect(p.requests.contains { $0.hasSuffix("053A0001.CR3") }, "read again")
        p.protected = []
        let r = try run(c, dir, delete: true)
        #expect(first.deleted == 1); #expect(r.deleted == 1); #expect(p.files[k] != nil); #expect(p.files["cfex/100EOSR3/053A0004.CR3"] != nil); #expect(p.files["cfex/100EOSR3/053A0005.CR3"] != nil)
        #expect(p.files["cfex/100EOSR3/053A0002.WAV"] == nil, "the voice memo goes with its photo")
    }

    @Test func showsProgressAndStopsPartwayThroughDeleting() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        try c.refresh(); _ = try run(c, dir)
        let i = c.info, card = try #require(i.cards.first)
        var seen: [ImportProgress] = [], importer: Importer!
        importer = Importer(phone: CanonSource(card, camera: c, info: i), folder: dir.appendingPathComponent("in"), dataFolder: dir.appendingPathComponent("data"),
                            deleter: StopAfter(2, CanonDeleter(card: card, camera: c)) { importer.cancel() }) { seen.append($0) }
        let r = try importer.run()
        let checking = seen.filter { $0.phase == .checking && $0.filesTotal == 5 }
        #expect(checking.first?.filesDone == 0); #expect(checking.allSatisfy { $0.bytesDone <= $0.bytesTotal && $0.filesDone <= 5 })
        #expect(zip(checking, checking.dropFirst()).allSatisfy { $0.bytesDone <= $1.bytesDone }, "never goes backwards")
        #expect(seen.last { $0.phase == .deleting }?.filesTotal == 6)
        #expect(p.deletes.count == 2, "\(p.deletes)"); #expect(p.files.keys.filter { $0.hasPrefix("cfex") }.count == 4)
        #expect(r.deleteNote?.contains("You stopped it") == true, "\(r.deleteNote ?? "")")
    }

    /// Presses Stop after a number of files.
    private struct StopAfter: PhotoDeleter {
        let n: Int, real: PhotoDeleter, stop: () -> Void
        init(_ n: Int, _ real: PhotoDeleter, _ stop: @escaping () -> Void) { self.n = n; self.real = real; self.stop = stop }
        func delete(_ files: [PhoneFile], done: @escaping (Int) throws -> Void) throws { try real.delete(files) { if $0 == n { stop() }; try done($0) } }
    }

    @Test func leavesFilesTooBigForWiFi() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        let big = "cfex/100EOSR3/053A0099.MP4"; p.files[big] = Data(repeating: 7, count: 300_000)
        try c.refresh()
        let i = c.info, card = try #require(i.cards.first)
        let importer = { (deleter: PhotoDeleter?) -> Importer in
            let s = CanonSource(card, camera: c, info: i); s.alwaysCopied = 200_000; s.patience = 0; s.sample = 1...200_000
            return Importer(phone: s, folder: dir.appendingPathComponent("in"), dataFolder: dir.appendingPathComponent("data"), deleter: deleter) { _ in }
        }
        let all = p.files.keys.filter { $0.hasPrefix("cfex") }.count
        #expect(try importer(nil).countNew() == all - 1)
        // Even with a file of the same name and size already here, it isn't fetched to compare.
        let r = try importer(CanonDeleter(card: card, camera: c)).run()
        #expect(r.copied == all - 1); #expect(!r.complete)
        #expect(r.problems.count == 1 && r.problems[0].reason.contains("too long"), "\(r.problems)")
        #expect(p.files[big] != nil, "not deleted"); #expect(!p.requests.contains { $0.hasSuffix("0099.MP4") }, "never fetched")
        try Data(repeating: 8, count: 300_000).write(to: dir.appendingPathComponent("in/053A0099.MP4"))
        _ = try importer(CanonDeleter(card: card, camera: c)).run()
        #expect(p.files[big] != nil, "not deleted for a matching name and size"); #expect(!p.requests.contains { $0.hasSuffix("0099.MP4") })
        #expect(try importer(nil).countNew() == 0, "so it doesn't keep trying")
    }

    @Test func copiesBigFilesFromAFastCamera() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        let big = "cfex/100EOSR3/053A0099.MP4"; p.files[big] = Data(repeating: 7, count: 300_000)
        try c.refresh()
        let i = c.info, card = try #require(i.cards.first), all = p.files.keys.filter { $0.hasPrefix("cfex") }.count
        let source = { let s = CanonSource(card, camera: c, info: i); s.alwaysCopied = 200_000; s.sample = 1...200_000; return s }
        let importer = { (s: CanonSource, d: PhotoDeleter?) in
            Importer(phone: s, folder: dir.appendingPathComponent("in"), dataFolder: dir.appendingPathComponent("data"), deleter: d) { _ in } }
        #expect(c.speed == nil)
        #expect(try importer(source(), nil).countNew() == all, "times a photo first"); #expect(c.speed != nil)
        #expect(!p.requests.contains { $0.hasSuffix("0099.MP4") }, "without fetching the video")
        let r = try importer(source(), CanonDeleter(card: card, camera: c)).run()
        #expect(r.complete && r.copied == all, "\(r.problems)")
        #expect(try Data(contentsOf: dir.appendingPathComponent("in/053A0099.MP4")) == Data(repeating: 7, count: 300_000))
        #expect(p.files[big] == nil, "deleted once it's been copied and checked")
    }

    @Test func neverDeletesAFolderOrAChangedFile() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        try c.refresh()
        let root = "/ccapi/ver110/contents", name = root + "/cfex/100EOSR3/053A0001.CR3"
        guard case .file(let f) = try CanonSource(try #require(c.info.cards.first), camera: c, info: c.info).item("DCIM/100EOSR3/053A0001.CR3") else { Issue.record("no file"); return }
        for bad in [root, root + "/", root + "/cfex", root + "/cfex/100EOSR3", root + "/cfex/100EOSR3/", root + "/cfex/100EOSR3/..", root + "/cfex/../x.CR3", "/ccapi/ver100/x/y.z", ""] {
            #expect(try !c.delete(bad, f), "\(bad)")
        }
        #expect(try !c.delete(name, PhoneFile(path: f.path, size: f.size + 1, created: f.created, modified: f.modified)))
        #expect(try !c.delete(name, PhoneFile(path: f.path, size: f.size, created: f.created, modified: f.modified?.addingTimeInterval(1))))
        #expect(p.deletes.isEmpty)
        #expect(try c.delete(name, f)); #expect(p.deletes == [name])
    }

    @Test func saysSoWhenTheCameraRefusesToDelete() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        try c.refresh(); p.refuseDeletes = true
        let r = try run(c, dir, delete: true)
        #expect(r.copied == 6); #expect(r.deleted == 0); #expect(r.deleteNote?.contains("error 400") == true, "\(r.deleteNote ?? "")"); #expect(p.deletes.count == 1, "stopped at the first refusal")
    }

    @Test func copiesOneCardExactlyAndOnlyOnce() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        try c.refresh()
        #expect(c.info.id == "camera:Canon EOS R3:12"); #expect(Cameras.model(of: c.info.id) == "Canon EOS R3"); #expect(Cameras.model(of: "camera:X") == "X"); #expect(c.info.cards.map(\.type) == ["CFexpress", "SD"]); #expect(!c.info.byCable)
        p.busy = 2
        let r = try run(c, dir)
        #expect(r.complete); #expect(r.copied == 6); #expect(r.items == 5)
        for (k, d) in p.files where k.hasPrefix("cfex") { #expect(try Data(contentsOf: dir.appendingPathComponent("in/" + (k as NSString).lastPathComponent)) == d) }
        #expect(!p.requests.contains { $0.contains("/contents/sd") }, "left the unticked card alone")
        p.requests = []
        #expect(try run(c, dir).inFolder == 6); #expect(!p.requests.contains { $0.hasSuffix(".CR3") }, "nothing was sent twice")
    }

    @Test func theSameCardInAReaderIsAlreadyImported() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        try c.refresh(); _ = try run(c, dir)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        for (k, d) in p.files where k.hasPrefix("cfex") {
            let u = dir.appendingPathComponent("card/DCIM/" + k.dropFirst(5))
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try d.write(to: u)
            try FileManager.default.setAttributes([.modificationDate: f.date(from: "2027-01-01 09:30:0\(d.count % 10)")!], ofItemAtPath: u.path)
        }
        let card = CardInfo(id: "x", root: dir.appendingPathComponent("card"), volume: "x", type: "CFexpress", photos: 5)
        let r = try Importer(phone: CardSource(card, camera: c.info), folder: dir.appendingPathComponent("in"), dataFolder: dir.appendingPathComponent("data")).run()
        #expect(r.copied == 0); #expect(r.inFolder == 6)
    }

    @Test func reportsAPhotoThatArrivesShort() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        try c.refresh(); p.short = true
        let r = try? run(c, dir)
        #expect(r?.complete != true)
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("in").path)) ?? []
        #expect(!saved.contains { $0.hasSuffix(".CR3") }, "\(saved)")
    }

    @Test func needsTheRightPassword() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        p.password = "right"
        #expect(throws: (any Error).self) { try c.refresh() }
        #expect(c.info.needsPassword); #expect(!c.info.nameKnown); #expect(c.info.cards.isEmpty)
        c.setLogin("me", "wrong"); #expect(throws: (any Error).self) { try c.refresh() }; #expect(c.info.needsPassword)
        c.setLogin("me", "right"); try c.refresh()
        #expect(!c.info.needsPassword); #expect(try run(c, dir).copied == 6)
    }

    @Test func noticesAReusedNameAfterTheCardIsWiped() throws {
        let (p, c, dir) = try camera(); defer { try? FileManager.default.removeItem(at: dir) }
        try c.refresh(); _ = try run(c, dir)
        let card = try #require(c.info.cards.first), source = CanonSource(card, camera: c, info: c.info), before = try source.version()
        p.files = ["cfex/100EOSR3/053A0001.CR3": Data("new photo".utf8)]
        #expect(try source.version() != before)
        #expect(try run(c, dir).copied == 1)
        #expect(try Data(contentsOf: dir.appendingPathComponent("in/053A0001.CR3")).count == 90_001, "the first one is untouched")
    }

    @Test func onlyTrustsTheAddressThatAnswered() {
        let x = { (h: String) -> String in "<modelName>Canon EOS R3</modelName><a>http://\(h):8080/ccapi</a>" }
        #expect(CanonWiFi.camera(from: x("10.0.0.5"), uuid: "demo", host: "10.0.0.5")?.model == "Canon EOS R3")
        #expect(CanonWiFi.uuid(from: "<UDN>uuid:12-AB</UDN>") == "12-AB"); #expect(CanonWiFi.uuid(from: "<UDN></UDN>") == nil)
        #expect(CanonWiFi.camera(from: x("example.com"), uuid: "demo", host: "10.0.0.5") == nil)
    }
}
