import Foundation
import ImageIO
import DiskArbitration

/// A memory card from a camera, in a card reader.
public struct CardInfo: Identifiable, Hashable, Sendable {
    public let id: String            // stays the same until the card is formatted
    public let root: URL
    public let volume: String        // "EOS_DIGITAL"
    /// "CFexpress" or "SD", or nil if the Mac can't tell.
    public var type: String?
    public var photos: Int

    public init(id: String, root: URL, volume: String, type: String?, photos: Int) {
        self.id = id; self.root = root; self.volume = volume; self.type = type; self.photos = photos
    }
}

/// A camera's card, read straight from the card. Every file in DCIM counts,
/// because cameras don't keep a list of what's in their library.
public final class CardSource: PhoneSource {
    public let id: String
    public let name: String
    public var kind: String { "camera" }
    private let files: FolderPhone
    private let root: URL

    public init(_ card: CardInfo, camera: PhoneInfo) {
        id = camera.id
        name = camera.name
        root = card.root
        files = FolderPhone(root: card.root, id: camera.id, name: camera.name)
    }

    public func list(_ folder: String) throws -> [String] { try files.list(folder) }
    public func item(_ path: String) throws -> PhoneItem { try files.item(path) }
    public func read(_ path: String, _ piece: (UnsafeRawBufferPointer) throws -> Void) throws { try files.read(path, piece) }
    public func isConnected() -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent("DCIM").path) }

    /// One path for each photo or video. A RAW file, its JPEG and its voice memo
    /// are one photo.
    public func library() throws -> [String]? {
        var out: [String] = []
        for folder in try list("DCIM").sorted() where !folder.hasPrefix(".") {
            guard case .folder = try item("DCIM/" + folder) else { continue }
            var seen = Set<String>()
            for n in try list("DCIM/" + folder).sorted() where !n.hasPrefix(".") {
                guard case .file = try item("DCIM/\(folder)/\(n)"), seen.insert(Filing.baseStem(n).lowercased()).inserted else { continue }
                out.append("DCIM/\(folder)/\(n)")
            }
        }
        return out
    }
}

/// Deletes files from a card. The importer has already proved each one has an
/// identical copy. Files protected in the camera are left alone.
public struct CardDeleter: PhotoDeleter {
    let root: URL
    public init(_ card: CardInfo) { root = card.root }

    public func delete(_ files: [PhoneFile], done: @escaping (Int) throws -> Void) throws {
        var failed = 0
        for (i, f) in files.enumerated() where f.path.hasPrefix("DCIM/") {
            try done(i)
            let u = root.appendingPathComponent(f.path)
            guard Disk.size(u) == f.size, access(u.path, W_OK) == 0 else { failed += 1; continue }
            do { try FileManager.default.removeItem(at: u) } catch { failed += 1 }
        }
        if failed > 0 { throw PhoneError.failed("They may be protected, or the card may be locked.") }
    }
}

public enum Cameras {
    public static let idPrefix = "camera:"
    /// Cameras with one CFexpress slot and one SD slot.
    public static let takeBoth: Set = ["Canon EOS R3", "Canon EOS R5", "Canon EOS R5 Mark II", "Canon EOS R6 Mark III"]

    /// Cameras whose cards are in a reader now. Each card is looked at once, until
    /// it's taken out.
    public static func available() -> [PhoneInfo] {
        let keys: [URLResourceKey] = [.volumeUUIDStringKey, .volumeNameKey, .volumeIsInternalKey, .volumeIsLocalKey]
        let volumes = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: .skipHiddenVolumes) ?? [])
            .filter { isCardFormat($0) }
        var found: [Look] = []
        lock.lock()
        let known = looks
        lock.unlock()
        for v in volumes {
            let r = try? v.resourceValues(forKeys: Set(keys))
            guard r?.volumeIsLocal != false else { continue }
            let id = r?.volumeUUIDString ?? v.path
            if let l = known[id], l.card.root == v { found.append(l); continue }
            if let l = look(v, id: id, volume: r?.volumeName ?? v.lastPathComponent, type: cardType(v)) { found.append(l) }
        }
        lock.lock()
        looks = Dictionary(found.map { ($0.card.id, $0) }) { a, _ in a }
        lock.unlock()
        return group(found)
    }

    /// Counts the photos again next time, after an import.
    public static func forget() { lock.withLock { looks = [:] } }

    /// For testing: folders on this Mac laid out like cards.
    public static func from(folders: [(URL, String?)]) -> [PhoneInfo] {
        group(folders.compactMap { look($0.0, id: $0.0.path, volume: $0.0.lastPathComponent, type: $0.1) })
    }

    /// The same camera has the same ID in a reader and over Wi-Fi.
    static func id(model: String, serial: String) -> String {
        let s = serial.drop { $0 == "0" }
        return idPrefix + model + (s.isEmpty ? "" : ":" + s)
    }

    /// "Canon EOS R3", from the ID made above.
    public static func model(of id: String) -> String {
        id.split(separator: ":").dropFirst().first.map(String.init) ?? "Camera"
    }

    /// A card in a reader beats Wi-Fi, being far faster.
    public static func merge(_ reader: [PhoneInfo], _ wifi: [PhoneInfo]) -> [PhoneInfo] {
        reader + wifi.filter { w in !reader.contains { $0.id == w.id } }
    }

    public static func source(_ card: CardInfo, in camera: PhoneInfo, fresh: Bool = true) throws -> PhoneSource {
        card.root.isFileURL ? CardSource(card, camera: camera) : try CanonWiFi.shared.source(card, in: camera, fresh: fresh)
    }

    public static func deleter(_ card: CardInfo, in camera: PhoneInfo) throws -> PhotoDeleter {
        card.root.isFileURL ? CardDeleter(card) : try CanonWiFi.shared.deleter(card, in: camera)
    }

    struct Look { var card: CardInfo; var model: String; var serial: String }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var looks: [String: Look] = [:]

    static func group(_ looks: [Look]) -> [PhoneInfo] {
        Dictionary(grouping: looks) { Self.id(model: $0.model, serial: $0.serial) }.map { id, l in
            var p = PhoneInfo(id: id, name: l[0].model, kind: "camera", byCable: true)
            p.cards = l.map(\.card).sorted { ($0.type ?? "~", $0.volume) < ($1.type ?? "~", $1.volume) }
            return p
        }.sorted { $0.name < $1.name }
    }

    /// Cards are always FAT or exFAT. Leaving out everything else means macOS
    /// doesn't ask for permission to look at backup disks.
    private static func isCardFormat(_ u: URL) -> Bool {
        var s = statfs()
        guard statfs(u.path, &s) == 0 else { return false }
        let format = withUnsafeBytes(of: s.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return ["exfat", "msdos"].contains(format)
    }

    private static func look(_ root: URL, id: String, volume: String, type: String?) -> Look? {
        let fm = FileManager.default
        let dcim = root.appendingPathComponent("DCIM")
        guard let folders = try? fm.contentsOfDirectory(at: dcim, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { return nil }
        var stems = 0, newest: [URL] = []
        for f in folders.sorted(by: { $0.path > $1.path }) {
            let files = ((try? fm.contentsOfDirectory(at: f, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []).sorted { $0.path > $1.path }
            stems += Set(files.map { Filing.baseStem($0.lastPathComponent).lowercased() }).count
            if newest.count < 20 { newest += files.prefix(20 - newest.count) }
        }
        var model = "", serial = ""
        for f in newest where model.isEmpty {
            guard let s = CGImageSourceCreateWithURL(f as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] else { continue }
            model = ((p[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] as? String ?? "").trimmingCharacters(in: .whitespaces)
            serial = ((p[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifBodySerialNumber] as? String ?? "")
                .trimmingCharacters(in: .whitespaces)
        }
        return Look(card: CardInfo(id: id, root: root, volume: volume, type: type, photos: stems),
                    model: model.isEmpty ? "Camera" : model, serial: serial)
    }

    /// What sort of card the reader says it is, if it does.
    private static func cardType(_ u: URL) -> String? {
        guard let session = DASessionCreate(nil), let disk = DADiskCreateFromVolumePath(nil, session, u as CFURL),
              let d = DADiskCopyDescription(disk) as? [CFString: Any] else { return nil }
        let says = [kDADiskDescriptionDeviceProtocolKey, kDADiskDescriptionDeviceModelKey, kDADiskDescriptionMediaNameKey]
            .compactMap { d[$0] as? String }.joined(separator: " ")
        return type(from: says)
    }

    static func type(from says: String) -> String? {
        let s = says.lowercased(), cf = s.contains("cfexpress") || s.contains("cfx"), sd = s.contains("secure digital") || s.contains(#/\bsd(xc|hc)?\b/#)
        return cf == sd ? nil : cf ? "CFexpress" : "SD"     // a reader for both doesn't say which
    }
}
