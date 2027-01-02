import Foundation

/// One file on the phone, as the phone's own file system describes it.
public struct PhoneFile: Hashable, Sendable {
    public var path: String          // "DCIM/100APPLE/IMG_0001.HEIC", no leading slash
    public var size: Int64
    public var created: Date?
    public var modified: Date?

    public init(path: String, size: Int64, created: Date?, modified: Date?) {
        self.path = path
        self.size = size
        self.created = created
        self.modified = modified
    }

    public var name: String { (path as NSString).lastPathComponent }
    public var folder: String { (path as NSString).deletingLastPathComponent }
}

public enum PhoneItem: Sendable {
    case file(PhoneFile)
    case folder
    case other                       // symlinks, sockets: nothing to copy
}

public enum PhoneError: LocalizedError, Equatable {
    case notFound(String)
    case refused(String)             // the phone won't let us look
    case disconnected
    case locked
    case notTrusted
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let p): return "\(p) isn't there any more"
        case .refused(let p): return "access to \(p) was refused"
        case .disconnected: return "It disconnected. Everything copied so far is safe; reconnect it and import again to carry on."
        case .locked: return "The phone is locked. Unlock it and try again."
        case .notTrusted: return "Unlock the phone, tap Trust when it asks, then try again."
        case .failed(let m): return m
        }
    }
}

/// Something laid out like an iPhone's media folder. There are two: a real
/// phone (`AFCPhone`) and a folder on this Mac (`FolderPhone`, for testing).
/// Read-only on purpose. Deleting goes through `ImageCaptureDeleter`, so that the
/// phone updates its own photo library.
public protocol PhoneSource: AnyObject {
    var id: String { get }
    var name: String { get }
    /// Names of the items in a folder. Throws rather than returning a partial list.
    func list(_ folder: String) throws -> [String]
    func item(_ path: String) throws -> PhoneItem
    /// Reads a file from start to end, handing over each piece in order.
    func read(_ path: String, _ piece: (UnsafeRawBufferPointer) throws -> Void) throws
    /// False once the connection is gone, so one bad file can be told from a pulled cable.
    func isConnected() -> Bool
    /// "phone" or "camera", for messages.
    var kind: String { get }
    /// A path for each photo and video, or nil if the Photos database has the list.
    func library() throws -> [String]?
    /// Changes whenever there might be something new, or nil to use the Photos database.
    func version() throws -> String?
    /// Whether the camera has been told not to let this file be deleted.
    func isProtected(_ path: String) throws -> Bool
    /// True if stopping partway through a file would upset it.
    var finishesFiles: Bool { get }
    /// Bigger files than this aren't copied, as they'd take hours.
    var sizeLimit: Int64? { get }
    /// Called before leaving a file out for being too big, with what else is there.
    func checkSpeed(_ files: [PhoneFile])
}

public extension PhoneSource {
    var kind: String { "phone" }
    func library() throws -> [String]? { nil }
    func version() throws -> String? { nil }
    var finishesFiles: Bool { false }
    var sizeLimit: Int64? { nil }
    func checkSpeed(_ files: [PhoneFile]) {}
    func isProtected(_ path: String) throws -> Bool { false }
}

/// A folder on this Mac with the same layout as a phone.
public final class FolderPhone: PhoneSource {
    public let id: String
    public let name: String
    private let root: URL

    public init(root: URL, id: String = "folder", name: String = "Test iPhone") {
        self.root = root
        self.id = id
        self.name = name
    }

    public func list(_ folder: String) throws -> [String] {
        let url = root.appendingPathComponent(folder)
        guard FileManager.default.fileExists(atPath: url.path) else { throw PhoneError.notFound(folder) }
        return try FileManager.default.contentsOfDirectory(atPath: url.path)
    }

    public func item(_ path: String) throws -> PhoneItem {
        let url = root.appendingPathComponent(path)
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { throw PhoneError.notFound(path) }
        switch a[.type] as? FileAttributeType {
        case .typeDirectory: return .folder
        case .typeRegular:
            return .file(PhoneFile(path: path, size: (a[.size] as? NSNumber)?.int64Value ?? 0,
                                   created: a[.creationDate] as? Date, modified: a[.modificationDate] as? Date))
        default: return .other
        }
    }

    public func read(_ path: String, _ piece: (UnsafeRawBufferPointer) throws -> Void) throws {
        let h = try FileHandle(forReadingFrom: root.appendingPathComponent(path))
        defer { try? h.close() }
        _ = fcntl(h.fileDescriptor, F_NOCACHE, 1)
        while let d = try h.read(upToCount: 1 << 20), !d.isEmpty { try d.withUnsafeBytes(piece) }
    }

    public func isConnected() -> Bool { FileManager.default.fileExists(atPath: root.path) }
}
