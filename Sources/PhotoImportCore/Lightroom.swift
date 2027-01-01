import Foundation
import SQLite3

/// A Lightroom Classic catalog on this Mac. Only ever opened read-only.
public struct LightroomCatalog: Identifiable, Hashable, Sendable {
    public let url: URL
    public var id: String { url.path }
    public var name: String { url.deletingPathExtension().lastPathComponent }

    public init(url: URL) { self.url = url }

    /// Every catalog Spotlight knows about, leaving out Lightroom's own backups.
    public static func find() -> [LightroomCatalog] {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["kMDItemFSName == \"*.lrcat\"c"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text.split(separator: "\n").map(String.init)
            .filter { !$0.contains("/Backups/") && !$0.contains("/.Trash/") && FileManager.default.fileExists(atPath: $0) }
            .map { LightroomCatalog(url: URL(fileURLWithPath: $0)) }
            .sorted { $0.name < $1.name }
    }

    static func key(_ name: String, _ size: Int64) -> String { name.lowercased() + "\t" + String(size) }

    /// Which of these files (see `key`) the catalog has, and where Lightroom
    /// keeps each. Lightroom notes every file's original name and exact size
    /// when it's imported, as "capture time:name:size".
    func files(matching wanted: Set<String>) throws -> [String: [URL]] {
        // With Lightroom closed, SQLite can't open its catalog read-only unless told
        // that nothing is writing to it. That's checked again at the end.
        let isOpen = { FileManager.default.fileExists(atPath: url.path + "-wal") }
        let changed = { try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date }
        let closed = !isOpen(), before = changed()
        let address = closed ? url.absoluteString + "?immutable=1" : url.absoluteString
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let sql = """
        SELECT f.importHash, r.absolutePath || d.pathFromRoot || f.idx_filename FROM AgLibraryFile f
        JOIN AgLibraryFolder d ON d.id_local = f.folder JOIN AgLibraryRootFolder r ON r.id_local = d.rootFolder
        WHERE f.importHash IS NOT NULL
        """
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_open_v2(address, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              sqlite3_busy_timeout(db, 5000) == SQLITE_OK,
              sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
            throw PhoneError.failed("this Lightroom catalog couldn't be read (\(String(cString: sqlite3_errmsg(db)))), so it wasn't used to skip photos")
        }
        var found: [String: [URL]] = [:]
        while true {
            let step = sqlite3_step(st)
            if step == SQLITE_DONE {
                guard !closed || (!isOpen() && changed() == before) else {
                    throw PhoneError.failed("Lightroom changed this catalog while it was being read, so it wasn't used to skip photos")
                }
                return found
            }
            guard step == SQLITE_ROW else {
                throw PhoneError.failed("this Lightroom catalog couldn't be read to the end, so it wasn't used to skip photos")
            }
            guard let h = sqlite3_column_text(st, 0), let p = sqlite3_column_text(st, 1) else { continue }
            let hash = String(cString: h)
            guard let a = hash.firstIndex(of: ":"), let b = hash.lastIndex(of: ":"), a < b,
                  let size = Int64(hash[hash.index(after: b)...]) else { continue }
            let k = Self.key(String(hash[hash.index(after: a)..<b]), size)
            if wanted.contains(k) { found[k, default: []].append(URL(fileURLWithPath: String(cString: p))) }
        }
    }
}
