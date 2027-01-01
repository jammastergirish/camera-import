import Foundation
import CryptoKit

enum Disk {
    static func size(_ url: URL) -> Int64? {
        var s = stat()
        guard lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int64(s.st_size)
    }

    static func exists(_ url: URL) -> Bool {
        var s = stat()
        return lstat(url.path, &s) == 0
    }

    /// SHA-256 of a file read back from the disk itself, not from memory.
    static func sha256(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        _ = fcntl(h.fileDescriptor, F_NOCACHE, 1)
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let d = try h.read(upToCount: 4 << 20), !d.isEmpty else { return false }
            hash.update(data: d)
            return true
        }) {}
        return hex(hash.finalize())
    }

    static func hex(_ d: SHA256.Digest) -> String { d.map { String(format: "%02x", $0) }.joined() }

    /// Moves a file into place. Fails if anything is already there: it never replaces a file.
    static func moveIntoPlace(_ from: URL, _ to: URL) throws {
        try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        if renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 { return }
        guard errno == ENOTSUP else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // Some external disks (exFAT) can't do that in one step; moveItem also refuses to replace.
        try FileManager.default.moveItem(at: from, to: to)
    }

    static func freeBytes(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
            ?? (try? FileManager.default.attributesOfFileSystem(forPath: url.path)[.systemFreeSize] as? NSNumber)?.int64Value
    }
}
