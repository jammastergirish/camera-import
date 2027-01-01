import Foundation
import SQLite3

/// Reads a copy of the phone's Photos database to find out which files are in
/// the library. Apple doesn't document it and changes it between iOS versions,
/// so the columns are checked first.
struct PhotosDatabase {
    /// "DCIM/100APPLE/IMG_0001.HEIC" for every photo and video in the library.
    /// Leaves out Recently Deleted, and files that other apps (WhatsApp, for
    /// one) keep in photo storage without showing them in the library.
    private(set) var library: [String] = []

    init(_ url: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw PhoneError.failed("the Photos database couldn't be opened")
        }
        func rows(_ sql: String) throws -> [[String]] {
            var st: OpaquePointer?
            defer { sqlite3_finalize(st) }
            var step = sqlite3_prepare_v2(db, sql, -1, &st, nil), out: [[String]] = []
            if step == SQLITE_OK {
                step = sqlite3_step(st)
                while step == SQLITE_ROW {
                    out.append((0..<sqlite3_column_count(st)).map { i in sqlite3_column_text(st, i).map { String(cString: $0) } ?? "" })
                    step = sqlite3_step(st)
                }
            }
            guard step == SQLITE_DONE else {
                throw PhoneError.failed("the Photos database couldn't be read: \(String(cString: sqlite3_errmsg(db)))")
            }
            return out
        }
        guard try rows("PRAGMA quick_check(1)").first?.first == "ok" else {
            throw PhoneError.failed("the Photos database changed while it was being copied")
        }
        let columns = Set(try rows("PRAGMA table_info(ZASSET)").map { $0[1] })
        guard columns.isSuperset(of: ["ZDIRECTORY", "ZFILENAME", "ZTRASHEDSTATE", "ZSAVEDASSETTYPE"]) else {
            throw PhoneError.failed("this iOS version lays out its Photos database in a way this app doesn't know")
        }
        library = try rows("""
        SELECT ZDIRECTORY || '/' || ZFILENAME FROM ZASSET
        WHERE ZTRASHEDSTATE = 0 AND ZSAVEDASSETTYPE IS NOT 14 AND ZDIRECTORY IS NOT NULL AND ZFILENAME IS NOT NULL
        ORDER BY Z_PK
        """).map { $0[0] }
    }
}
