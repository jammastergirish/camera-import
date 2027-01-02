import Testing
import Foundation
import ImageIO
import CoreGraphics
import SQLite3
@testable import PhotoImportCore

/// A phone that misbehaves on request.
final class FaultyPhone: PhoneSource {
    let real: FolderPhone
    var cutShort: Set<String> = []          // delivers all but the last byte
    var changing: Set<String> = []          // grows every time it's looked at
    var refused: Set<String> = []
    var unplugAfterReads = Int.max
    private(set) var reads: [String] = []
    private var looks = 0
    init(_ real: FolderPhone) { self.real = real }
    var id: String { real.id }
    var name: String { real.name }
    func isConnected() -> Bool { reads.count <= unplugAfterReads }
    func list(_ f: String) throws -> [String] {
        if refused.contains(f) { throw PhoneError.refused(f) }
        return try real.list(f)
    }
    func item(_ p: String) throws -> PhoneItem {
        if case .file(var f) = try real.item(p), changing.contains(p) { looks += 1; f.modified = Date(timeIntervalSince1970: Double(looks)); return .file(f) }
        return try real.item(p)
    }
    func read(_ p: String, _ piece: (UnsafeRawBufferPointer) throws -> Void) throws {
        reads.append(p)
        if reads.count > unplugAfterReads { throw PhoneError.failed("read error") }
        guard cutShort.contains(p) else { return try real.read(p, piece) }
        var d = Data()
        try real.read(p) { d.append(contentsOf: $0) }
        try d.dropLast().withUnsafeBytes(piece)
    }
}

final class Fixture {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("photo-import-test-" + UUID().uuidString)
    var phoneRoot: URL { dir.appendingPathComponent("phone") }
    var dest: URL { dir.appendingPathComponent("dest") }
    lazy var phone = FaultyPhone(FolderPhone(root: phoneRoot, id: "UDID123456", name: "Test/Phone"))

    init() throws { try FileManager.default.createDirectory(at: phoneRoot.appendingPathComponent("DCIM/100APPLE"), withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: dir) }

    @discardableResult
    func add(_ path: String, _ data: Data, created: String = "2026-03-04") throws -> Data {
        let u = phoneRoot.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: u)
        let d = Self.date(created)
        try FileManager.default.setAttributes([.creationDate: d, .modificationDate: d], ofItemAtPath: u.path)
        return data
    }
    static func date(_ s: String) -> Date {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: s + " 12:00")!
    }
    static func random(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255) }) }
    var status: [String: (trashed: Int, type: Int)] = [:]     // by asset path; default: in the library
    var extraAssets: [String] = []                            // in the library, but with no file on the phone
    var handmadeDatabase = false
    var deleter: PhotoDeleter?
    var catalogs: [LightroomCatalog] = []
    var again = false
    var data: URL { dir.appendingPathComponent("data") }

    func sql(_ path: String, _ sql: String) throws {
        let u = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(u.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
        sqlite3_close(db)
    }
    func database(_ s: String) throws { handmadeDatabase = true; try sql("phone/PhotoData/Photos.sqlite", s) }

    /// Writes the phone's Photos database to match its files: one asset per photo.
    func writeDatabase() throws {
        guard !handmadeDatabase else { return }
        var assets: [String: String] = [:]
        for root in ["DCIM", "PhotoData/CPLAssets"] {
            for p in (try? FileManager.default.subpathsOfDirectory(atPath: phoneRoot.appendingPathComponent(root).path)) ?? [] {
                let path = root + "/" + p, ext = (p as NSString).pathExtension
                guard !ext.isEmpty, ext != "AAE" else { continue }
                let key = (path as NSString).deletingLastPathComponent + "/" + Filing.baseStem((p as NSString).lastPathComponent)
                if assets[key] == nil || ext == "HEIC" { assets[key] = path }
            }
        }
        try? FileManager.default.removeItem(at: phoneRoot.appendingPathComponent("PhotoData/Photos.sqlite"))
        var s = "CREATE TABLE ZASSET (Z_PK INTEGER PRIMARY KEY, ZDIRECTORY TEXT, ZFILENAME TEXT, ZTRASHEDSTATE INTEGER, ZSAVEDASSETTYPE INTEGER);"
        for p in assets.values.sorted() + extraAssets {
            let st = status[p] ?? (0, 3), n = p as NSString
            s += "INSERT INTO ZASSET VALUES (NULL,'\(n.deletingLastPathComponent)','\(n.lastPathComponent)',\(st.trashed),\(st.type));"
        }
        try sql("phone/PhotoData/Photos.sqlite", s)
    }

    func catalog(_ files: [(name: String, size: Int, at: URL)]) throws {
        try sql("LR.lrcat", "CREATE TABLE AgLibraryRootFolder (id_local INTEGER, absolutePath TEXT); CREATE TABLE AgLibraryFolder (id_local INTEGER, rootFolder INTEGER, pathFromRoot TEXT); CREATE TABLE AgLibraryFile (importHash TEXT, folder INTEGER, idx_filename TEXT);")
        for (i, f) in files.enumerated() {
            try sql("LR.lrcat", "INSERT INTO AgLibraryRootFolder VALUES (\(i),'\(f.at.deletingLastPathComponent().path)/'); INSERT INTO AgLibraryFolder VALUES (\(i),\(i),''); INSERT INTO AgLibraryFile VALUES ('820334588.5:\(f.name):\(f.size)',\(i),'\(f.at.lastPathComponent)');")
        }
        catalogs = [LightroomCatalog(url: dir.appendingPathComponent("LR.lrcat"))]
    }

    func run() throws -> ImportResult {
        try writeDatabase()
        return try Importer(phone: phone, folder: dest, dataFolder: data, again: again, deleter: deleter, skipping: catalogs).run()
    }
    func saved(_ p: String) -> Data? { try? Data(contentsOf: dest.appendingPathComponent(p)) }
    func photos() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dest.path)) ?? []).sorted() }
}

/// Moves photos to Recently Deleted in the fixture's Photos database, as a phone does.
final class FakeDeleter: PhotoDeleter {
    unowned let f: Fixture
    var asked: [String] = [], works = true
    init(_ f: Fixture) { self.f = f }
    func delete(_ files: [PhoneFile], done: @escaping (Int) throws -> Void) throws {
        asked += files.map(\.path)
        guard works else { throw PhoneError.failed("No.") }
        for p in files.map(\.path) { f.status[p] = (1, 3) }
        try f.writeDatabase()
    }
}

@Suite struct ImporterTests {
    @Test func importsAtTheSameTimeKeepEachOthersRecords() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("record-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let each = 300
        let file = { (n: Int) in PhoneFile(path: "DCIM/100APPLE/IMG_\(n).HEIC", size: Int64(n), created: nil, modified: Date(timeIntervalSince1970: 1e9)) }
        // All opened before any is added to, which is when they'd overwrite each other.
        let records = try (0..<4).map { _ in try Record(folder: dir) }
        nonisolated(unsafe) let shared = records
        DispatchQueue.concurrentPerform(iterations: 4) { d in
            for n in 0..<each { try! shared[d].add(file(n), device: "phone\(d)", .init(sha256: "sha-\(d)-\(n)", path: "/x/\(d)/IMG_\(n).HEIC")) }
        }
        let after = try Record(folder: dir, readOnly: true)
        for d in 0..<4 { for n in 0..<each { #expect(after.entry(file(n), device: "phone\(d)")?.sha256 == "sha-\(d)-\(n)") } }
        let lines = try String(contentsOf: dir.appendingPathComponent(Record.fileName), encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 4 * each + 1); #expect(lines.allSatisfy { $0.split(separator: "\t").count == 7 })
    }

    let heic = "DCIM/100APPLE/IMG_0001.HEIC"

    @Test func copiesEveryFileOfAPhotoIntoOneFolder() throws {
        let f = try Fixture()
        let photo = try f.add(heic, Fixture.random(3_500_001))
        let video = try f.add("DCIM/100APPLE/IMG_0001.MOV", Fixture.random(70))
        let recipe = try f.add("DCIM/100APPLE/IMG_0001.AAE", Fixture.random(5))
        let edit = try f.add("PhotoData/Mutations/DCIM/100APPLE/IMG_0001/Adjustments/FullSizeRender.heic", Fixture.random(77))
        try f.add("PhotoData/Mutations/DCIM/100APPLE/IMG_0001/Adjustments/Adjustments.plist", Fixture.random(9))
        let cloud = try f.add("PhotoData/CPLAssets/group1/ABC ünï.PNG", Fixture.random(99))
        let r = try f.run()
        #expect(r.complete, "\(r)"); #expect(r.items == 2); #expect(r.copied == 5)
        #expect(f.photos() == ["ABC ünï.PNG", "IMG_0001-edited.heic", "IMG_0001.AAE", "IMG_0001.HEIC", "IMG_0001.MOV"])
        #expect(f.saved("IMG_0001.HEIC") == photo); #expect(f.saved("IMG_0001.MOV") == video)
        #expect(f.saved("IMG_0001-edited.heic") == edit); #expect(f.saved("ABC ünï.PNG") == cloud)
        #expect(f.saved("IMG_0001.AAE") == recipe)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.data.path) == ["Import record.tsv"])
        let a = try FileManager.default.attributesOfItem(atPath: f.dest.appendingPathComponent("IMG_0001.HEIC").path)
        #expect(a[.creationDate] as? Date == Fixture.date("2026-03-04")); #expect(a[.modificationDate] as? Date == Fixture.date("2026-03-04"))
    }

    @Test func leavesOutDeletedPhotosAndOtherAppsFiles() throws {
        let f = try Fixture()
        try f.add(heic, Fixture.random(10))
        for n in 2...3 { try f.add("DCIM/100APPLE/IMG_000\(n).HEIC", Fixture.random(10)) }
        f.status = ["DCIM/100APPLE/IMG_0002.HEIC": (1, 3), "DCIM/100APPLE/IMG_0003.HEIC": (0, 14)]
        let r = try f.run()
        #expect(r.complete); #expect(r.items == 1); #expect(f.photos() == ["IMG_0001.HEIC"])
    }

    @Test func secondRunCopiesNothingEvenAfterPhotosMoveAway() throws {
        let f = try Fixture()
        let d = try f.add(heic, Fixture.random(1000))
        _ = try f.run()
        let second = try f.run()
        #expect(second.copied == 0); #expect(second.inFolder == 1); #expect(second.moved == 0)
        try FileManager.default.removeItem(at: f.dest.appendingPathComponent("IMG_0001.HEIC"))
        let r = try f.run()
        #expect(r.copied == 0); #expect(r.moved == 1); #expect(r.inFolder == 0); #expect(r.complete); #expect(f.photos().isEmpty)
        f.again = true
        #expect(try f.run().copied == 1); #expect(f.saved("IMG_0001.HEIC") == d)
    }

    @Test func keepsTheOriginalBesideAnEditedCopy() throws {
        let f = try Fixture()
        let d = try f.add(heic, Fixture.random(1000))
        _ = try f.run()
        let edit = { (name: String, text: String) in try Data(text.utf8).write(to: f.dest.appendingPathComponent(name)) }
        try edit("IMG_0001.HEIC", "edited")
        #expect(try f.run().copied == 1); #expect(try f.run().copied == 0, "only once")
        try edit("IMG_0001.HEIC", "edited more")
        #expect(try f.run().copied == 0, "the original is already there")
        #expect(f.photos() == ["IMG_0001.HEIC", "IMG_0001_original.HEIC"])
        #expect(f.saved("IMG_0001_original.HEIC") == d); #expect(f.saved("IMG_0001.HEIC") == Data("edited more".utf8))
        try edit("IMG_0001_original.HEIC", "edited too")
        #expect(try f.run().copied == 1); #expect(f.saved("IMG_0001_original v2.HEIC") == d)
        // A newer version from the phone is still "v2", and its original is kept too.
        let newer = try f.add(heic, Fixture.random(900), created: "2026-05-06")
        #expect(try f.run().copied == 1); #expect(f.saved("IMG_0001 v2.HEIC") == newer)
        try edit("IMG_0001 v2.HEIC", "edited")
        #expect(try f.run().copied == 1); #expect(f.saved("IMG_0001 v2_original.HEIC") == newer)
        #expect(f.photos().count == 5)
    }

    @Test func savedNamesSayWhichPhotoTheyAre() {
        for n in ["IMG_0001 (2).HEIC", "IMG_0001 (2) v2.HEIC", "IMG_0001 (2)_original.HEIC", "IMG_0001 (2)_original v2.HEIC", "IMG_0001 (2) v2_original.HEIC"] {
            #expect(Filing.parse(saved: n) == ("img_0001", 2), "\(n)")
        }
    }

    @Test func copiesAgainIfTheSavedCopyIsCutShort() throws {
        let f = try Fixture()
        let d = try f.add(heic, Fixture.random(1000))
        _ = try f.run()
        try Data("cut".utf8).write(to: f.dest.appendingPathComponent("IMG_0001.HEIC"))
        #expect(try f.run().copied == 1)
        #expect(f.saved("IMG_0001_original.HEIC") == d)
        #expect(f.saved("IMG_0001.HEIC") == Data("cut".utf8), "never replaces a file, even a bad one")
    }

    @Test func reusedNamesStayApart() throws {
        let f = try Fixture()
        let a = try f.add(heic, Fixture.random(50))
        let b = try f.add("DCIM/200APPLE/IMG_0001.HEIC", Fixture.random(50))
        let bm = try f.add("DCIM/200APPLE/IMG_0001.MOV", Fixture.random(60))
        _ = try f.run()
        #expect(f.saved("IMG_0001.HEIC") == a); #expect(f.saved("IMG_0001 (2).HEIC") == b); #expect(f.saved("IMG_0001 (2).MOV") == bm)
        // An edit made later joins the right photo.
        let e = try f.add("PhotoData/Mutations/DCIM/200APPLE/IMG_0001/Adjustments/FullSizeRender.heic", Fixture.random(5))
        _ = try f.run()
        #expect(f.saved("IMG_0001-edited (2).heic") == e)
        // Names stay unique even once earlier photos have moved to Lightroom.
        for n in f.photos() { try FileManager.default.removeItem(at: f.dest.appendingPathComponent(n)) }
        try f.add("DCIM/300APPLE/IMG_0001.HEIC", Fixture.random(50))
        _ = try f.run()
        #expect(f.photos() == ["IMG_0001 (3).HEIC"])
    }

    @Test func checksTheFolderForFilesItDidntPutThere() throws {
        let f = try Fixture()
        let same = try f.add(heic, Fixture.random(50))
        let mine = try f.add("DCIM/100APPLE/IMG_0002.HEIC", Fixture.random(50))
        try f.add("DCIM/100APPLE/IMG_0003.HEIC", Fixture.random(50))
        try FileManager.default.createDirectory(at: f.dest, withIntermediateDirectories: true)
        try same.write(to: f.dest.appendingPathComponent("IMG_0001.HEIC"))
        let other = Fixture.random(51)                         // same name, different size
        try other.write(to: f.dest.appendingPathComponent("IMG_0002.HEIC"))
        try Fixture.random(50).write(to: f.dest.appendingPathComponent("IMG_0003.HEIC")) // same name and size, different photo
        let d = FakeDeleter(f); f.deleter = d
        let r = try f.run()
        #expect(r.inFolder == 2); #expect(r.copied == 1); #expect(r.complete)
        #expect(f.saved("IMG_0002.HEIC") == other); #expect(f.saved("IMG_0002 (2).HEIC") == mine)
        #expect(Set(d.asked) == [heic, "DCIM/100APPLE/IMG_0002.HEIC"], "a look-alike is never grounds for deleting")
        #expect(r.deleted == 2)
    }

    @Test func reportsShortAndChangingFilesAndKeepsNeither() throws {
        let f = try Fixture()
        for n in 1...3 { try f.add("DCIM/100APPLE/IMG_000\(n).HEIC", Fixture.random(50)) }
        f.phone.cutShort = [heic]; f.phone.changing = ["DCIM/100APPLE/IMG_0002.HEIC"]
        let d = FakeDeleter(f); f.deleter = d
        let r = try f.run()
        #expect(!r.complete); #expect(r.copied == 1); #expect(f.photos() == ["IMG_0003.HEIC"])
        #expect(Set(r.problems.map(\.path)) == [heic, "DCIM/100APPLE/IMG_0002.HEIC"])
        #expect(d.asked == ["DCIM/100APPLE/IMG_0003.HEIC"]); #expect(r.deleted == 1)
    }

    @Test func picksUpAfterACablePull() throws {
        let f = try Fixture()
        for n in 1...5 { try f.add("DCIM/100APPLE/IMG_000\(n).HEIC", Fixture.random(50)) }
        f.phone.unplugAfterReads = 3                            // the database, then two photos
        #expect(throws: PhoneError.disconnected) { try f.run() }
        #expect(f.photos().count == 2)
        f.phone.unplugAfterReads = .max
        let r = try f.run()
        #expect(r.copied == 3); #expect(r.inFolder == 2); #expect(r.complete)
    }

    @Test func stopsWhenCancelledAndDeletesNothing() throws {
        let f = try Fixture(); try f.add(heic, Fixture.random(50)); try f.writeDatabase()
        final class Box: @unchecked Sendable { var i: Importer? }
        let box = Box(), d = FakeDeleter(f)
        let i = Importer(phone: f.phone, folder: f.dest, dataFolder: f.data, deleter: d) { if $0.phase == .copying { box.i?.cancel() } }
        box.i = i
        let r = try i.run()
        #expect(r.cancelled); #expect(!r.complete); #expect(f.photos().isEmpty); #expect(d.asked.isEmpty)
    }

    @Test func reportsTheLastFilesCopied() throws {
        let f = try Fixture()
        for n in 1...5 { try f.add("DCIM/100APPLE/IMG_000\(n).HEIC", Fixture.random(50)) }
        try f.writeDatabase()
        final class Box: @unchecked Sendable { var last = ImportProgress() }
        let box = Box()
        _ = try Importer(phone: f.phone, folder: f.dest, dataFolder: f.data) { box.last = $0 }.run()
        #expect(box.last.recentPhotos.count == 5, "the app makes its thumbnails from this")
    }

    @Test func anUnreadableLibraryStopsTheImport() throws {
        let f = try Fixture(); try f.add(heic, Fixture.random(50))
        try f.database("CREATE TABLE SOMETHING (A INTEGER);")
        #expect(throws: PhoneError.self) { try f.run() }
        #expect(f.photos().isEmpty)
    }

    @Test func countsPhotosOnlyInICloud() throws {
        let f = try Fixture(); try f.add(heic, Fixture.random(50))
        f.extraAssets = ["DCIM/100APPLE/IMG_0002.HEIC"]
        let r = try f.run()
        #expect(r.complete); #expect(r.items == 2); #expect(r.onlyInCloud == 1)
    }

    @Test func readsALightroomCatalogWhileLightroomIsClosed() throws {
        let f = try Fixture(), u = f.dir.appendingPathComponent("My Catalog #1?.lrcat")
        var db: OpaquePointer?
        #expect(sqlite3_open(u.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, """
        PRAGMA journal_mode=WAL; CREATE TABLE AgLibraryRootFolder (id_local INTEGER, absolutePath TEXT); CREATE TABLE AgLibraryFolder (id_local INTEGER, rootFolder INTEGER, pathFromRoot TEXT);
        CREATE TABLE AgLibraryFile (importHash TEXT, folder INTEGER, idx_filename TEXT); INSERT INTO AgLibraryRootFolder VALUES (1,'/a/'); INSERT INTO AgLibraryFolder VALUES (1,1,'');
        INSERT INTO AgLibraryFile VALUES ('1.5:A.JPG:7',1,'A.JPG');
        """, nil, nil, nil) == SQLITE_OK)
        let wanted = Set([LightroomCatalog.key("A.JPG", 7)]), c = LightroomCatalog(url: u)
        #expect(try c.files(matching: wanted).count == 1, "while it's open")
        sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
        sqlite3_close(db)
        // Lightroom removes these when it quits. The Mac's own SQLite keeps them.
        for end in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: u.path + end) }
        #expect(try c.files(matching: wanted).count == 1, "while it's closed")
        #expect(!FileManager.default.fileExists(atPath: u.path + "-shm"), "nothing left beside the catalog")
    }

    @Test func findsPhotosAfterTheFolderIsRenamed() throws {
        let f = try Fixture(), old = f.dir.appendingPathComponent("Pictures/Imported from iOS/P"), new = f.dir.appendingPathComponent("Pictures/Imported/P")
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        let path = old.appendingPathComponent("1.JPG").path
        #expect(Record.current(path) == path)
        try Data("x".utf8).write(to: new.appendingPathComponent("1.JPG"))
        #expect(Record.current(path) == new.appendingPathComponent("1.JPG").path)
    }

    // MARK: Camera cards

    /// A card with real JPEGs on it that say they're from an EOS R3.
    private func card(_ dir: URL, _ names: [String], model: String = "Canon EOS R3") throws -> CardInfo {
        for (i, n) in names.enumerated() {
            let u = dir.appendingPathComponent("DCIM/100EOSR3/" + n)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard !n.hasSuffix(".WAV") else { try Fixture.random(300 + i).write(to: u); continue }
            let c = CGContext(data: nil, width: 8 + i, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            let d = CGImageDestinationCreateWithURL(u as CFURL, "public.jpeg" as CFString, 1, nil)!
            CGImageDestinationAddImage(d, c.makeImage()!, [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: model],
                                                           kCGImagePropertyExifDictionary: [kCGImagePropertyExifBodySerialNumber: "0012"]] as CFDictionary)
            #expect(CGImageDestinationFinalize(d))
        }
        return try #require(Cameras.from(folders: [(dir, "CFexpress")]).first?.cards.first)
    }

    private func run(_ c: CardInfo, _ f: Fixture, delete: Bool = false) throws -> ImportResult {
        let camera = try #require(Cameras.from(folders: [(c.root, c.type)]).first)
        return try Importer(phone: CardSource(c, camera: camera), folder: f.dest, dataFolder: f.data, deleter: delete ? CardDeleter(c) : nil).run()
    }

    @Test func recognisesACamerasCards() throws {
        let f = try Fixture(), a = f.dir.appendingPathComponent("cf"), b = f.dir.appendingPathComponent("sd"), other = f.dir.appendingPathComponent("r5")
        _ = try card(a, ["053A0001.JPG", "053A0002.JPG"]); _ = try card(b, ["053A0001.JPG"]); _ = try card(other, ["1.JPG"], model: "Canon EOS R5")
        let cameras = Cameras.from(folders: [(b, "SD"), (a, "CFexpress"), (other, nil), (f.dir.appendingPathComponent("nothing"), nil)])
        #expect(cameras.map(\.name) == ["Canon EOS R3", "Canon EOS R5"])
        #expect(cameras[0].id == "camera:Canon EOS R3:12"); #expect(cameras[0].isCamera)
        #expect(cameras[0].cards.map(\.type) == ["CFexpress", "SD"]); #expect(cameras[0].cards.map(\.photos) == [2, 1])
    }

    @Test func importsACardOnceEvenAfterATimeZoneChange() throws {
        let f = try Fixture(), dir = f.dir.appendingPathComponent("cf")
        let c = try card(dir, ["053A0001.CR3.JPG", "053A0002.JPG", "053A0002.WAV"])
        let r = try run(c, f)
        #expect(r.copied == 3); #expect(r.items == 2); #expect(r.complete); #expect(f.photos().count == 3)
        #expect(f.saved("053A0002.WAV") == (try Data(contentsOf: dir.appendingPathComponent("DCIM/100EOSR3/053A0002.WAV"))))
        for n in try FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("DCIM/100EOSR3"), includingPropertiesForKeys: nil) {
            let m = try FileManager.default.attributesOfItem(atPath: n.path)[.modificationDate] as! Date
            try FileManager.default.setAttributes([.modificationDate: m.addingTimeInterval(-8 * 3600)], ofItemAtPath: n.path)
        }
        #expect(try run(c, f).copied == 0); #expect(try run(c, f).inFolder == 3)
    }

    @Test func aBackupCardWithTheSamePhotosAddsNothing() throws {
        let f = try Fixture(), a = f.dir.appendingPathComponent("cf"), b = f.dir.appendingPathComponent("sd")
        let c = try card(a, ["053A0001.JPG", "053A0002.JPG"])
        try FileManager.default.copyItem(at: a, to: b)
        var total = try run(c, f)
        total.add(try run(try #require(Cameras.from(folders: [(b, "SD")]).first?.cards.first), f))
        #expect(total.copied == 2); #expect(total.inFolder == 2); #expect(total.complete); #expect(f.photos().count == 2)
    }

    @Test func deletesFromACardOnlyWhatMatchesExactly() throws {
        let f = try Fixture(), dir = f.dir.appendingPathComponent("cf"), on = { dir.appendingPathComponent("DCIM/100EOSR3/" + $0) }
        let c = try card(dir, ["053A0001.JPG", "053A0002.JPG", "053A0003.JPG", "053A0003.WAV", "053A0004.JPG"])
        #expect(try run(c, f).copied == 5)
        // A different photo with the same name, size and date as one already imported.
        let date = try FileManager.default.attributesOfItem(atPath: on("053A0001.JPG").path)[.modificationDate]!
        var d = try Data(contentsOf: on("053A0001.JPG")); d[d.count / 2] ^= 1
        try d.write(to: on("053A0001.JPG")); try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: on("053A0001.JPG").path)
        try Data("edited".utf8).write(to: f.dest.appendingPathComponent("053A0002.JPG"))    // the Mac's copy no longer matches
        try FileManager.default.removeItem(at: f.dest.appendingPathComponent("053A0003.WAV")) // half of this photo is missing
        let r = try run(c, f, delete: true)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("DCIM/100EOSR3").path).sorted()
        #expect(left == ["053A0001.JPG", "053A0003.JPG", "053A0003.WAV"], "\(left)")
        #expect(f.saved("053A0002_original.JPG") != nil, "kept the original before deleting it")
        #expect(r.deleted == 2); #expect(r.deleteNote?.contains("2 were left on the camera") == true, "\(r.deleteNote ?? "")")
    }

    @Test func leavesProtectedPhotosOnTheCard() throws {
        let f = try Fixture(), dir = f.dir.appendingPathComponent("cf"), c = try card(dir, ["053A0001.JPG", "053A0002.JPG"])
        let p = dir.appendingPathComponent("DCIM/100EOSR3/053A0001.JPG").path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: p)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: p) }
        let r = try run(c, f, delete: true)
        #expect(r.deleted == 1); #expect(FileManager.default.fileExists(atPath: p)); #expect(r.deleteNote?.contains("protected") == true)
    }

    @Test func worksOutTheCardTypeFromTheReader() {
        #expect(Cameras.type(from: "USB ProGrade CFexpress Reader") == "CFexpress"); #expect(Cameras.type(from: "Secure Digital Built In SDXC Reader") == "SD")
        #expect(Cameras.type(from: "USB Dual CFexpress SD Reader") == nil); #expect(Cameras.type(from: "USB Mass Storage Device") == nil)
    }

    // MARK: Several phones

    @Test func givesEachPhoneItsOwnFolder() {
        let name = PhoneFolders.name
        #expect(name("Sam's iPhone", "a", [:]) == "Sam's iPhone")
        #expect(name("iPhone", "b", ["a": "iPhone"]) == "iPhone (2)")
        #expect(name("iphone", "b", ["a": "iPhone"]) == "iphone (2)", "the Mac's disk ignores case")
        #expect(name("iPhone", "b", ["b": "iPhone (2)"]) == "iPhone (2)", "keeps its number")
        #expect(name("New name", "a", ["a": "Old name"]) == "New name")
        #expect(name("../a/b:c", "a", [:]) == "-a-b-c"); #expect(name(" .. ", "a", [:]) == "iPhone")
    }

    @Test func twoPhonesWithTheSameFileNamesStayApart() throws {
        let a = try Fixture(), b = try Fixture()
        let one = try a.add(heic, Fixture.random(50)), two = try b.add(heic, Fixture.random(50))
        try a.writeDatabase(); try b.writeDatabase()
        let run = { (f: Fixture, id: String, sub: String) in
            try Importer(phone: FolderPhone(root: f.phoneRoot, id: id), folder: a.dest.appendingPathComponent(sub), dataFolder: a.data).run()
        }
        #expect(PhoneFolders.firstPhone(dataFolder: a.data) == nil)
        #expect(try run(a, "a", "A").copied == 1); #expect(try run(b, "b", "B").copied == 1)
        #expect(a.saved("A/IMG_0001.HEIC") == one); #expect(a.saved("B/IMG_0001.HEIC") == two)
        #expect(try run(a, "a", "A").inFolder == 1); #expect(try run(b, "b", "B").inFolder == 1)
        #expect(PhoneFolders.firstPhone(dataFolder: a.data) == "a")
    }

    // MARK: Looking for new photos

    @Test func countsNewFilesWithoutTouchingAnything() throws {
        let f = try Fixture()
        try f.add(heic, Fixture.random(50)); try f.add("DCIM/100APPLE/IMG_0002.HEIC", Fixture.random(60))
        try f.writeDatabase()
        let count = { try Importer(phone: f.phone, folder: f.dest, dataFolder: f.data).countNew() }
        #expect(try count() == 2)
        #expect(!FileManager.default.fileExists(atPath: f.dest.path)); #expect(!FileManager.default.fileExists(atPath: f.data.path))
        #expect(try f.run().copied == 2)
        let record = try Data(contentsOf: f.data.appendingPathComponent(Record.fileName))
        #expect(try count() == 0)
        try FileManager.default.removeItem(at: f.dest.appendingPathComponent("IMG_0001.HEIC"))
        #expect(try count() == 0, "moving a photo out doesn't bring it back")
        try f.add("DCIM/100APPLE/IMG_0003.HEIC", Fixture.random(70)); try f.writeDatabase()
        #expect(try count() == 1)
        #expect(try Data(contentsOf: f.data.appendingPathComponent(Record.fileName)) == record)
    }

    @Test func noticesWhenTheLibraryChanges() throws {
        let f = try Fixture(); try f.add(heic, Fixture.random(50)); try f.writeDatabase()
        let first = try Importer.libraryVersion(f.phone)
        #expect(try Importer.libraryVersion(f.phone) == first)
        try f.add("PhotoData/Photos.sqlite-wal", Fixture.random(40))
        #expect(try Importer.libraryVersion(f.phone) != first)
    }

    // MARK: Deleting

    @Test func recognisesThePhonesIDWithoutItsZeros() {
        let same = ImageCaptureDeleter.samePhone
        #expect(same("00001234-0ABCDEF012345600", "00001234-00ABCDEF012345600"))
        #expect(same("00001234-00abcdef012345600", "00001234-00ABCDEF012345600"))
        #expect(!same("00001234-0ABCDEF012345601", "00001234-00ABCDEF012345600"))
        #expect(!same("", "")); #expect(!same("0", "00001234-00ABCDEF012345600"))
    }

    @Test func findsPhotosInImageCapturesList() {
        let f = { (n: String, s: Int64) in PhoneFile(path: "DCIM/100APPLE/" + n, size: s, created: nil, modified: nil) }
        let m = { ImageCaptureDeleter.match($0, $1) }
        // As seen on a real phone: shown under another name.
        #expect(m([f("IMG_0001.PNG", 5), f("IMG_0002.MOV", 9)], [(["IMG_0001.PNG", "IMG_0001.PNG"], 5), (["IMG_0900.MOV", "IMG_0002.MOV"], 9)]) == [0, 1])
        #expect(m([f("IMG_1.MOV", 9)], [(["IMG_1.MOV"], 8)]) == [], "wrong size")
        #expect(m([f("IMG_1.MOV", 9)], [(["IMG_1.MOV"], 9), (["IMG_2.MOV", "IMG_1.MOV"], 9)]) == [], "could be either")
        #expect(m([f("IMG_1.MOV", 9), f("img_1.mov", 9)], [(["IMG_1.MOV"], 9)]) == [], "two wanted, one listed")
    }

    @Test func deletesOnlyWhatHasAGoodCopyNow() throws {
        let f = try Fixture()
        for n in 1...3 { try f.add("DCIM/100APPLE/IMG_000\(n).HEIC", Fixture.random(50)) }
        #expect(try f.run().deleted == 0, "never without being asked")
        try Fixture.random(50).write(to: f.dest.appendingPathComponent("IMG_0001.HEIC"))       // damaged, same size
        try FileManager.default.removeItem(at: f.dest.appendingPathComponent("IMG_0002.HEIC")) // moved away
        let d = FakeDeleter(f); f.deleter = d
        let r = try f.run()
        #expect(d.asked == ["DCIM/100APPLE/IMG_0003.HEIC"]); #expect(r.deleted == 1)
        #expect(r.deleteNote?.hasPrefix("2 were left on the phone") == true, "\(r.deleteNote ?? "")")
    }

    @Test func aRefusedDeleteIsReported() throws {
        let f = try Fixture(); try f.add(heic, Fixture.random(50))
        let d = FakeDeleter(f); d.works = false; f.deleter = d
        let r = try f.run()
        #expect(r.copied == 1); #expect(r.deleted == 0); #expect(r.deleteNote?.contains("No.") == true)
    }

    // MARK: Lightroom

    @Test func skipsWhatLightroomHasByNameAndExactSize() throws {
        let f = try Fixture()
        for n in 1...2 { try f.add("DCIM/100APPLE/IMG_000\(n).HEIC", Fixture.random(50)) }
        try f.catalog([("IMG_0001.HEIC", 50, f.dir.appendingPathComponent("gone.HEIC")), ("IMG_0002.HEIC", 51, f.dir.appendingPathComponent("gone2.HEIC"))])
        let r = try f.run()
        #expect(r.inLightroom == 1); #expect(r.copied == 1); #expect(r.complete); #expect(f.photos() == ["IMG_0002.HEIC"])
        #expect(!f.phone.reads.contains(heic))
    }

    @Test func aLightroomMatchMustBeIdenticalToAllowDeleting() throws {
        let f = try Fixture()
        let one = try f.add(heic, Fixture.random(50))
        try f.add("DCIM/100APPLE/IMG_0002.HEIC", Fixture.random(50))
        let lr1 = f.dir.appendingPathComponent("Holiday-1.HEIC"), lr2 = f.dir.appendingPathComponent("IMG_0002.HEIC")
        try one.write(to: lr1); try Fixture.random(50).write(to: lr2)      // second: same name and size, different photo
        try f.catalog([("IMG_0001.HEIC", 50, lr1), ("IMG_0002.HEIC", 50, lr2)])
        let d = FakeDeleter(f); f.deleter = d
        let r = try f.run()
        #expect(r.inLightroom == 2); #expect(f.photos().isEmpty); #expect(d.asked == [heic]); #expect(r.deleted == 1)
    }

    @Test func aBrokenCatalogIsReportedAndSkipsNothing() throws {
        let f = try Fixture(); try f.add(heic, Fixture.random(50))
        try Data("junk".utf8).write(to: f.dir.appendingPathComponent("LR.lrcat"))
        f.catalogs = [LightroomCatalog(url: f.dir.appendingPathComponent("LR.lrcat"))]
        let r = try f.run()
        #expect(r.copied == 1); #expect(r.problems.count == 1)
    }
}
