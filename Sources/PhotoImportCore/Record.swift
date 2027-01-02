import Foundation

/// The running record of every file copied: where it came from, its SHA-256
/// and where it went. One line per file in "Import record.tsv", only ever
/// added to. It lives outside the import folder, so it survives the photos
/// being moved into Lightroom. Imports from several devices can share it: each only
/// needs its own device's lines, and adds to wherever the end is at the time.
final class Record {
    struct Entry {
        var sha256: String
        var path: String             // where the copy was put
    }

    static let fileName = "Import record.tsv"
    private static let header = "imported_at\tdevice_id\tphone_path\tbytes\tmodified\tsha256\tpath\n"

    private let handle: FileHandle?           // nil when only reading
    private var exact: [String: Entry] = [:]           // this version of this file
    private var latest: [String: String] = [:]         // phone path → where its last copy went
    private var paths = Set<String>()                  // every copy made
    private var numbers: [String: Set<Int>] = [:]      // phone and "img_0001" → numbers given out

    /// With `readOnly`, nothing on disk is created or changed.
    init(folder: URL, readOnly: Bool = false) throws {
        let url = folder.appendingPathComponent(Self.fileName)
        var text = ""
        if readOnly {
            handle = nil
            if FileManager.default.fileExists(atPath: url.path) { text = String(decoding: try Data(contentsOf: url), as: UTF8.self) }
        } else {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                // Another import may have just made it.
                do { try Data(Self.header.utf8).write(to: url, options: .withoutOverwriting) }
                catch CocoaError.fileWriteFileExists {}
            }
            text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            let file = open(url.path, O_WRONLY | O_APPEND | O_CLOEXEC)
            guard file >= 0 else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path]) }
            handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        }
        for line in text.split(separator: "\n").dropFirst() {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 7 else { continue }       // a line cut short by a crash
            remember(key: f[1...4].joined(separator: "\t"), device: f[1], phonePath: f[2], Entry(sha256: f[5], path: Self.current(f[6])))
        }
        guard let handle else { return }
        if !text.hasSuffix("\n") { try handle.write(contentsOf: Data("\n".utf8)) }
    }

    /// The import folder used to be called "Imported from iOS". Finds photos that
    /// were there when they were recorded, if it's been renamed since.
    static func current(_ path: String) -> String {
        let old = "/Pictures/Imported from iOS/"
        guard path.contains(old), !Disk.exists(URL(fileURLWithPath: path)) else { return path }
        let new = path.replacingOccurrences(of: old, with: "/Pictures/Imported/")
        return Disk.exists(URL(fileURLWithPath: new)) ? new : path
    }

    private func remember(key: String, device: String, phonePath: String, _ e: Entry) {
        exact[key] = e
        paths.insert(e.path)
        latest[device + "\t" + phonePath] = e.path
        let (base, n) = Filing.parse(saved: (e.path as NSString).lastPathComponent)
        numbers[device + "\t" + base, default: []].insert(n)
    }

    private static func key(_ file: PhoneFile, _ device: String) -> String {
        var modified = file.modified.map { String(Int64(($0.timeIntervalSince1970 * 1000).rounded())) } ?? ""
        if device.hasPrefix(Cameras.idPrefix), let m = file.modified {
            // Cards store local time, to 2 seconds, so the same file's date moves when
            // the Mac changes time zone. Zones are multiples of 15 minutes apart.
            modified = String(Int64(m.timeIntervalSince1970.rounded(.down)) % 900 / 2)
        }
        return [device, file.path, String(file.size), modified].joined(separator: "\t")
    }

    func entry(_ file: PhoneFile, device: String) -> Entry? { exact[Self.key(file, device)] }

    /// Where any version of this file was last put.
    func lastPath(of phonePath: String, device: String) -> String? { latest[device + "\t" + phonePath] }

    /// Whether the app made this copy itself, so it's known which photo it is.
    func made(_ path: String) -> Bool { paths.contains(path) }

    func isUsed(_ base: String, _ number: Int, device: String) -> Bool { numbers[device + "\t" + base]?.contains(number) ?? false }

    func add(_ file: PhoneFile, device: String, _ e: Entry) throws {
        let key = Self.key(file, device)
        let line = [ISO8601DateFormatter().string(from: Date()), key, e.sha256, e.path].joined(separator: "\t") + "\n"
        guard let handle else { return }
        try handle.write(contentsOf: Data(line.utf8))
        remember(key: key, device: device, phonePath: file.path, e)
    }
}
