import Foundation
import CryptoKit

public struct ImportProgress: Sendable {
    public enum Phase: Sendable { case listing, copying, checking, deleting }     // checking is before deleting
    public var phase: Phase = .listing
    public var filesFound = 0
    public var filesTotal = 0        // files to copy or delete, or photos to check
    public var filesDone = 0
    public var bytesTotal: Int64 = 0
    public var bytesDone: Int64 = 0
    public var currentName = ""
    public var recentPhotos: [URL] = []   // the last 200 copied, newest first

    public init() {}
}

public struct ImportProblem: Identifiable, Hashable, Sendable {
    public var id: String { path + reason }
    public let path: String
    public let reason: String
}

public struct ImportResult: Sendable {
    public var items = 0             // photos and videos in the phone's library
    public var onPhone = 0           // the files they're made of
    public var onPhoneBytes: Int64 = 0
    public var copied = 0
    public var copiedBytes: Int64 = 0
    // Files that didn't need copying, by where they already are:
    public var inFolder = 0
    public var inLightroom = 0
    public var moved = 0             // imported earlier, and since moved out of the folder
    public var problems: [ImportProblem] = []
    /// Photos in the library whose full-size file isn't on the phone, almost
    /// always because iCloud has the only full copy.
    public var onlyInCloud = 0
    public var deleted = 0           // photos no longer in the phone's library
    /// Why photos that should have been deleted weren't.
    public var deleteNote: String?

    public init() {}

    /// Adds the result of another card in the same camera.
    public mutating func add(_ r: ImportResult) {
        items += r.items; onPhone += r.onPhone; onPhoneBytes += r.onPhoneBytes
        copied += r.copied; copiedBytes += r.copiedBytes
        inFolder += r.inFolder; inLightroom += r.inLightroom; moved += r.moved
        problems += r.problems.filter { !problems.contains($0) }
        onlyInCloud += r.onlyInCloud; deleted += r.deleted
        cancelled = cancelled || r.cancelled
        if let n = r.deleteNote { deleteNote = [deleteNote, n].compactMap { $0 }.joined(separator: " ") }
    }
    public var cancelled = false

    /// True only if every file in the phone's library has been copied and checked, now or before.
    public var complete: Bool { !cancelled && problems.isEmpty && copied + inFolder + inLightroom + moved == onPhone }
}

/// What can delete photos from a phone.
public protocol PhotoDeleter {
    /// Asks the phone to delete these files' photos. The importer checks for
    /// itself afterwards which ones have gone.
    /// Calls `done` with how many it's got through, if it knows. If that throws, it
    /// stops there.
    func delete(_ files: [PhoneFile], done: @escaping (Int) throws -> Void) throws
}

/// Copies every photo and video in a phone's library to one folder. The
/// phone's own Photos database says what's in the library: its storage also
/// holds deleted photos and other apps' files.
///
/// A file counts as copied only when all of these hold:
///   1. the phone delivered exactly as many bytes as it says the file has, and
///      the file didn't change on the phone meanwhile;
///   2. the bytes were flushed to the disk, read back from it, and have the
///      same SHA-256 as the bytes that arrived;
///   3. the file was moved into place without replacing anything;
///   4. the copy was written to "Import record.tsv".
public final class Importer: @unchecked Sendable {
    static let database = ["Photos.sqlite", "Photos.sqlite-wal", "Photos.sqlite-shm"]

    private let phone: PhoneSource
    private let root: URL            // photos and videos, no subfolders
    private let dataRoot: URL        // where "Import record.tsv" is
    private let again: Bool
    private let deleter: PhotoDeleter?
    private let catalogs: [LightroomCatalog]
    private var lightroom: [String: [URL]] = [:]     // where Lightroom keeps files that match
    private var staging: URL
    private let report: @Sendable (ImportProgress) -> Void
    private var progress = ImportProgress()
    private var lastReport = Date.distantPast
    private var result = ImportResult()
    private let cancelLock = NSLock()
    private var cancelRequested = false

    /// `again` copies photos that were imported before but have since left the folder.
    public init(phone: PhoneSource, folder: URL, dataFolder: URL, again: Bool = false, deleter: PhotoDeleter? = nil,
                skipping catalogs: [LightroomCatalog] = [], report: @escaping @Sendable (ImportProgress) -> Void = { _ in }) {
        self.phone = phone
        self.root = folder
        self.dataRoot = dataFolder
        self.again = again
        self.deleter = deleter
        self.catalogs = catalogs
        self.staging = folder.appendingPathComponent(".photo-import-\(UUID().uuidString)", isDirectory: true)
        self.report = report
    }

    public func cancel() { cancelLock.withLock { cancelRequested = true } }
    private func checkCancelled() throws { if cancelLock.withLock({ cancelRequested }) { throw CancellationError() } }

    /// Throws for anything that stops the whole import (disconnected, disk
    /// full). Trouble with single files is in the result's `problems`.
    public func run() throws -> ImportResult {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let record = try Record(folder: dataRoot)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        do {
            let items = try findFiles(library())
            progress.bytesDone = 0
            let found = items.flatMap(\.files)
            result.items = items.count
            result.onlyInCloud = items.filter { !$0.hasOriginal }.count
            result.onPhone = found.count
            result.onPhoneBytes = found.reduce(0) { $0 + $1.size }

            try searchLightroom(found)
            if found.contains(where: { isTooBig($0) && whereabouts($0, record) == nil }) { phone.checkSpeed(found) }

            let pending = found.filter { f in
                switch whereabouts(f, record) {
                case .folder: result.inFolder += 1
                case .lightroom: result.inLightroom += 1
                case .moved: result.moved += 1
                case nil:
                    guard isTooBig(f) else { return true }
                    problem(f.path, PhoneError.failed("At \(f.size.formatted(.byteCount(style: .file))), it would take too long at this speed. Connect the camera to your network with a cable, or put the card in a reader."))
                }
                return false
            }
            progress.filesTotal = pending.count
            progress.bytesTotal = pending.reduce(0) { $0 + $1.size }
            progress.phase = .copying
            tell(force: true)
            try checkSpace(progress.bytesTotal)

            let isPending = Set(pending)
            for item in items { try importItem(item, isPending, record) }
            tell(force: true)                       // so the last files copied aren't missed

            if let deleter {
                progress.phase = .checking
                tell(force: true)
                try deleteImported(items, record, deleter)
            }
        } catch is CancellationError {
            result.cancelled = true
        }
        return result
    }

    private func isTooBig(_ f: PhoneFile) -> Bool { phone.sizeLimit.map { f.size > $0 } ?? false }

    /// How many files `run` would copy. Changes nothing on disk.
    public func countNew() throws -> Int {
        let fm = FileManager.default
        staging = fm.temporaryDirectory.appendingPathComponent("photo-import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let record = try Record(folder: dataRoot, readOnly: true)
        let new = { (files: [PhoneFile]) in files.filter { self.whereabouts($0, record) == nil && !self.isTooBig($0) } }
        let all = try findFiles(library()).flatMap(\.files)
        if all.contains(where: { isTooBig($0) && whereabouts($0, record) == nil }) { phone.checkSpeed(all) }
        let missing = new(all)
        guard !missing.isEmpty else { return 0 }
        try searchLightroom(missing)
        return new(missing).count
    }

    /// Changes whenever the phone's library might have. Cheap to ask for.
    public static func libraryVersion(_ phone: PhoneSource) throws -> String {
        if let v = try phone.version() { return v }
        return try database.dropLast().map { name in
            do {
                guard case .file(let f) = try phone.item("PhotoData/" + name) else { return "-" }
                return "\(f.size) \(f.modified?.timeIntervalSince1970 ?? 0)"
            } catch PhoneError.notFound { return "-" }
        }.joined(separator: " ")
    }

    private func tell(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastReport) > 0.1 else { return }
        lastReport = Date()
        report(progress)
    }

    private func problem(_ path: String, _ error: Error) {
        result.problems.append(ImportProblem(path: path, reason: error.localizedDescription))
    }

    /// Stops the import if the trouble isn't with this one file.
    private func rethrowIfFatal(_ error: Error) throws {
        if error is CancellationError { throw error }
        if let e = error as? PhoneError, e == .disconnected { throw e }
        let ns = error as NSError
        let code = (ns.userInfo[NSUnderlyingErrorKey] as? NSError) ?? ns
        if code.domain == NSPOSIXErrorDomain && [ENOSPC, EROFS, EDQUOT].contains(Int32(code.code))
            || ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError {
            throw PhoneError.failed("The disk you're importing to is full. Everything copied so far is safe.")
        }
        if !Disk.exists(staging) { throw PhoneError.failed("The folder you're importing to has gone. Is its disk still connected?") }
        if !phone.isConnected() { throw PhoneError.disconnected }
    }

    private func checkSpace(_ need: Int64) throws {
        let spare: Int64 = 1_000_000_000
        guard need > 0, let free = Disk.freeBytes(root), free < need + spare else { return }
        let f = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        throw PhoneError.failed("Not enough space: this import needs \(f(need)) and the disk has \(f(free)) free. Nothing was copied.")
    }

    private enum Place { case folder, lightroom, moved }

    /// Where a file from the phone already is, if it needn't be copied. Files
    /// the app didn't put there itself count if name and exact size match.
    private func whereabouts(_ f: PhoneFile, _ record: Record) -> Place? {
        let entry = record.entry(f, device: phone.id)
        let recorded = entry.map { URL(fileURLWithPath: $0.path) }
        if let recorded, Disk.size(recorded) == f.size, recorded.deletingLastPathComponent().path == root.path { return .folder }
        if let url = Filing.name(f).map(root.appendingPathComponent), Disk.size(url) == f.size, !record.made(url.path) { return .folder }
        if !inLightroom(f).isEmpty { return .lightroom }
        // A copy that's still where it was put but the wrong size is damaged.
        if let recorded, !again, !Disk.exists(recorded) || Disk.size(recorded) == f.size { return .moved }
        return nil
    }

    // MARK: Listing

    /// One photo or video in the library, and every file it's made of.
    private struct Item {
        var path: String
        var files: [PhoneFile] = []
        var hasOriginal = false
        var unreadable = false       // part of it couldn't be looked at
    }

    private func findFiles(_ library: [String]) throws -> [Item] {
        // Each folder is listed once: file names by the photo they belong to.
        var folders: [String: [String: [String]]] = [:]
        func names(_ folder: String) throws -> [String: [String]] {
            if let f = folders[folder] { return f }
            var d: [String: [String]] = [:]
            do { for n in try phone.list(folder).sorted() { d[Filing.baseStem(n).lowercased(), default: []].append(n) } }
            catch PhoneError.notFound {}
            folders[folder] = d
            return d
        }
        var claimed = Set<String>()
        return try library.map { path in
            try checkCancelled()
            var item = Item(path: path)
            let folder = (path as NSString).deletingLastPathComponent
            let name = (path as NSString).lastPathComponent
            let edits = "PhotoData/Mutations/\(folder)/\((name as NSString).deletingPathExtension)/Adjustments"
            do {
                var paths = try (names(folder)[Filing.baseStem(name).lowercased()] ?? []).map { folder + "/" + $0 }
                paths += try names(edits).values.flatMap { $0 }.sorted().map { edits + "/" + $0 }
                for p in paths where claimed.insert(p).inserted {
                    guard case .file(let f) = try phone.item(p), Filing.name(f) != nil else { continue }
                    item.files.append(f)
                    progress.filesFound += 1
                    tell()
                }
            } catch {
                try rethrowIfFatal(error)
                problem(path, error)
                item.unreadable = true
            }
            item.hasOriginal = item.files.contains { $0.path.lowercased() == path.lowercased() }
            return item
        }
    }

    // MARK: Lightroom

    private func searchLightroom(_ files: [PhoneFile]) throws {
        let wanted = Set(files.compactMap(Self.lightroomKey))
        for c in catalogs {
            try checkCancelled()
            do { lightroom.merge(try c.files(matching: wanted)) { $0 + $1 } } catch { problem(c.url.path, error) }
        }
    }

    private static func lightroomKey(_ f: PhoneFile) -> String? {
        Filing.name(f).map { LightroomCatalog.key($0, f.size) }
    }

    private func inLightroom(_ f: PhoneFile) -> [URL] { Self.lightroomKey(f).flatMap { lightroom[$0] } ?? [] }

    // MARK: Copying

    private struct Staged {
        var file: PhoneFile
        var url: URL
        var sha256: String
    }

    /// Copies one file into the staging folder and proves the copy is good.
    private func stage(_ path: String) throws -> Staged {
        var lastError: Error = PhoneError.failed("unknown")
        for _ in 0..<3 {
            try checkCancelled()
            let startBytes = progress.bytesDone
            do { return try stageOnce(path) } catch {
                progress.bytesDone = startBytes
                lastError = error
                try rethrowIfFatal(error)
                if case PhoneError.notFound = error { throw error }
            }
        }
        throw lastError
    }

    private func stageOnce(_ path: String) throws -> Staged {
        guard case .file(let before) = try phone.item(path) else { throw PhoneError.failed("no longer a file") }
        let url = staging.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension((path as NSString).pathExtension)
        var ok = false
        defer { if !ok { try? FileManager.default.removeItem(at: url) } }

        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let out = try FileHandle(forWritingTo: url)
        var hash = SHA256(), got: Int64 = 0
        do {
            defer { try? out.close() }
            _ = fcntl(out.fileDescriptor, F_NOCACHE, 1)
            // A big video is worth interrupting all the same.
            let finish = phone.finishesFiles && before.size < 200_000_000
            try phone.read(path) { piece in
                if !finish { try checkCancelled() }
                hash.update(bufferPointer: piece)
                try out.write(contentsOf: piece)
                got += Int64(piece.count)
                progress.bytesDone += Int64(piece.count)
                tell()
            }
            try out.synchronize()
        }
        guard got == before.size else {
            throw PhoneError.failed("the \(phone.kind) says it has \(before.size) bytes but sent \(got)")
        }
        guard case .file(let after) = try phone.item(path), after == before else {
            throw PhoneError.failed("the file changed on the \(phone.kind) while it was being copied")
        }
        let arrived = Disk.hex(hash.finalize())
        guard try Disk.sha256(url) == arrived else {
            throw PhoneError.failed("what was read back from the disk isn't what the \(phone.kind) sent")
        }
        ok = true
        justRead[path] = before
        return Staged(file: before, url: url, sha256: arrived)
    }

    private func stageAll(_ files: [PhoneFile]) throws -> [Staged] {
        var out: [Staged] = []
        for f in files {
            progress.currentName = f.name
            tell()
            do { out.append(try stage(f.path)) } catch {
                try rethrowIfFatal(error)
                problem(f.path, error)
                progress.filesDone += 1
            }
        }
        return out
    }

    /// Copies what's new of one photo. All its files get matching names.
    private func importItem(_ item: Item, _ pending: Set<PhoneFile>, _ record: Record) throws {
        let photos = try stageAll(item.files.filter(pending.contains)).map { (copy: $0, name: Filing.name($0.file)!) }
        guard !photos.isEmpty else { return }

        // If part of this photo was imported before, the rest takes the same number.
        let before = item.files.lazy.compactMap { record.lastPath(of: $0.path, device: self.phone.id) }.first
        let number = try before.map { Filing.parse(saved: ($0 as NSString).lastPathComponent).number } ?? freeNumber(photos, record)
        for p in photos {
            try place(p.copy, root.appendingPathComponent(Filing.numbered(p.name, number)), record)
        }
    }

    /// What's in the import folder, as "img_0001 (2)" → file names. Read once,
    /// then kept up to date, because the folder can hold tens of thousands.
    private lazy var inFolder: [String: [String]] = {
        var d: [String: [String]] = [:]
        for n in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] { d[Self.slot(n), default: []].append(n) }
        return d
    }()

    private static func slot(_ saved: String) -> String {
        let p = Filing.parse(saved: saved)
        return "\(p.base) (\(p.number))"
    }

    /// iPhones reuse names like IMG_0001. Finds the first number no other photo
    /// from this phone has had, here or in an earlier import, so names stay unique
    /// in Lightroom too. Other phones have their own folders, so they don't count.
    private func freeNumber(_ copies: [(copy: Staged, name: String)], _ record: Record) throws -> Int {
        let base = Filing.parse(saved: copies[0].name).base
        var n = 1
        while true {
            let allOurs = try (inFolder["\(base) (\(n))"] ?? []).allSatisfy { name in
                let url = root.appendingPathComponent(name)
                guard let c = copies.first(where: { Filing.numbered($0.name, n).lowercased() == name.lowercased() }),
                      Disk.size(url) == c.copy.file.size else { return false }
                return try Disk.sha256(url) == c.copy.sha256
            }
            if allOurs && !record.isUsed(base, n, device: phone.id) { return n }
            n += 1
        }
    }

    /// Puts a checked copy where it belongs. If a different file is there, the
    /// new one is saved beside it: as "…_original" if that file is this one,
    /// edited since it was imported, or else as "… v2". Nothing is ever replaced.
    private func place(_ s: Staged, _ wanted: URL, _ record: Record) throws {
        let folder = wanted.deletingLastPathComponent()
        let edited = record.entry(s.file, device: phone.id).map { URL(fileURLWithPath: $0.path) }
            .flatMap { $0.deletingLastPathComponent().path == folder.path && Disk.exists($0) ? $0 : nil }
        let name = (edited ?? wanted).lastPathComponent
        do {
            var version = 1
            while true {
                let url = folder.appendingPathComponent(version == 1 ? name : Filing.spare(name, version, original: edited != nil))
                if Disk.exists(url) {
                    guard try Disk.size(url) == s.file.size && Disk.sha256(url) == s.sha256 else { version += 1; continue }
                    try FileManager.default.removeItem(at: s.url)      // the same bytes are already there
                } else {
                    var dates: [FileAttributeKey: Any] = [:]
                    dates[.creationDate] = s.file.created
                    dates[.modificationDate] = s.file.modified
                    try FileManager.default.setAttributes(dates, ofItemAtPath: s.url.path)
                    try Disk.moveIntoPlace(s.url, url)
                }
                try record.add(s.file, device: phone.id, .init(sha256: s.sha256, path: url.path))
                inFolder[Self.slot(url.lastPathComponent), default: []].append(url.lastPathComponent)
                progress.recentPhotos = [url] + progress.recentPhotos.prefix(199)
                result.copied += 1
                result.copiedBytes += s.file.size
                break
            }
        } catch {
            try rethrowIfFatal(error)
            problem(s.file.path, error)
        }
        progress.filesDone += 1
        tell()
    }

    // MARK: The phone's library

    private func library() throws -> [String] { try phone.library() ?? readDatabase().library }

    /// Takes a copy of the phone's Photos database and reads it. The phone may
    /// be writing to it, so if the copy doesn't hold together, takes another.
    private func readDatabase() throws -> PhotosDatabase {
        let work = staging.appendingPathComponent("database", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var lastError: Error = PhoneError.failed("unknown")
        for _ in 0..<3 {
            do {
                for name in Self.database {
                    let u = work.appendingPathComponent(name)
                    try? FileManager.default.removeItem(at: u)
                    do { try FileManager.default.moveItem(at: stage("PhotoData/" + name).url, to: u) }
                    catch PhoneError.notFound where name != "Photos.sqlite" {}
                }
                return try PhotosDatabase(work.appendingPathComponent("Photos.sqlite"))
            } catch {
                try rethrowIfFatal(error)
                lastError = error
            }
        }
        throw PhoneError.failed("Couldn't read the phone's photo library, so nothing was copied: \(lastError.localizedDescription)")
    }

    // MARK: Deleting

    private var justRead: [String: PhoneFile] = [:]     // whole, and checked, in this import

    /// Cameras reuse names, and a card can be written to by anything, so the file
    /// on the card is read again. A phone's date and size are enough. Over
    /// slow Wi-Fi so are a camera's, if `copy` still has the same date, to the second.
    private func isStill(_ f: PhoneFile, _ sha: String, _ copy: URL) throws -> Bool {
        guard phone.kind == "camera" else { return true }
        if phone.finishesFiles {
            if justRead[f.path] == f { return true }
            let date = try? FileManager.default.attributesOfItem(atPath: copy.path)[.modificationDate] as? Date
            if let date, let m = f.modified, abs(date.timeIntervalSince(m)) < 1, Disk.size(copy) == f.size { return true }
        }
        if isTooBig(f) { return false }
        var hash = SHA256()
        let finish = phone.finishesFiles && f.size < 200_000_000
        try phone.read(f.path) { if !finish { try checkCancelled() }; hash.update(bufferPointer: $0); progress.bytesDone += Int64($0.count); tell() }
        try checkCancelled()
        return Disk.hex(hash.finalize()) == sha
    }

    /// Whether this Mac has, right now, an identical copy of a file that's
    /// unchanged on the phone: where the app put it, or where Lightroom keeps it.
    private func isProven(_ f: PhoneFile, _ record: Record) throws -> Bool {
        guard case .file(let now) = try phone.item(f.path), now == f else { return false }
        let entry = record.entry(f, device: phone.id)
        if let entry {
            let url = URL(fileURLWithPath: entry.path)
            if Disk.size(url) == f.size, try Disk.sha256(url) == entry.sha256 { return try isStill(f, entry.sha256, url) }
        }
        let candidates = (inLightroom(f) + [root.appendingPathComponent(Filing.name(f)!)]).filter { Disk.size($0) == f.size }
        guard !candidates.isEmpty else { return false }
        // So far only name and size match, so compare the bytes themselves.
        let sha: String
        if let entry { sha = entry.sha256 } else {
            if isTooBig(f) { return false }
            let s = try stage(f.path)
            try? FileManager.default.removeItem(at: s.url)
            sha = s.sha256
        }
        guard let match = try candidates.first(where: { try Disk.sha256($0) == sha }), try isStill(f, sha, match) else { return false }
        try record.add(f, device: phone.id, .init(sha256: sha, path: match.path))
        return true
    }

    /// Deletes photos from the phone, but only those for which, right now,
    /// every file is unchanged on the phone and has a copy on this Mac that
    /// reads back with the recorded SHA-256.
    private func deleteImported(_ items: [Item], _ record: Record, _ deleter: PhotoDeleter) throws {
        var safe: [Item] = [], unproven = 0, protected = 0
        let toCheck = items.filter { $0.hasOriginal && !$0.unreadable }
        func count(_ done: Int, of total: Int, bytes: Int64) { progress.filesDone = done; progress.filesTotal = total; progress.bytesDone = bytes }
        var checked: Int64 = 0
        count(0, of: toCheck.count, bytes: 0)
        progress.bytesTotal = toCheck.flatMap(\.files).map(\.size).reduce(0, +)
        tell(force: true)
        for (i, item) in toCheck.enumerated() {
            defer { checked += item.files.map(\.size).reduce(0, +); count(i + 1, of: toCheck.count, bytes: checked); tell() }
            try checkCancelled()
            progress.currentName = (item.path as NSString).lastPathComponent
            tell()
            do {
                if try item.files.contains(where: { try phone.isProtected($0.path) }) { protected += 1; continue }
                if try item.files.allSatisfy({ try isProven($0, record) }) { safe.append(item) } else { unproven += 1 }
            } catch {
                try rethrowIfFatal(error)
                problem(item.path, PhoneError.failed("not deleted from the \(phone.kind): \(error.localizedDescription)"))
            }
        }
        var notes: [String] = []
        if protected > 0 { notes.append("\(protected) \(protected == 1 ? "is" : "are") protected in the camera, so \(protected == 1 ? "it was" : "they were") left there.") }
        if unproven > 0 {
            notes.append("\(unproven) \(unproven == 1 ? "was" : "were") left on the \(phone.kind), because no identical copy could be found on this Mac to check against.")
        }
        if !safe.isEmpty {
            try checkCancelled()
            let files = safe.flatMap(\.files)
            progress.currentName = ""
            progress.phase = .deleting
            count(0, of: files.count, bytes: 0)
            tell(force: true)
            var failure: String?
            do { try deleter.delete(files) { [self] n in progress.filesDone = n; tell(); try checkCancelled() } }
            catch { failure = (try? checkCancelled()) == nil ? "You stopped it." : error.localizedDescription }
            // Believe the phone's library, not the answer to the request.
            let ours = Set(safe.map(\.path))
            var left = ours.count
            for attempt in 0..<5 {
                if attempt > 0 { Thread.sleep(forTimeInterval: 1) }
                left = try library().filter(ours.contains).count
                if left == 0 || failure != nil { break }
            }
            result.deleted = ours.count - left
            if left > 0 { notes.append("\(left) couldn't be deleted from the \(phone.kind). " + (failure ?? "The \(phone.kind) still lists \(left == 1 ? "it" : "them") in its library.")) }
        }
        result.deleteNote = notes.isEmpty ? nil : notes.joined(separator: " ")
    }
}
