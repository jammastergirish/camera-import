import Foundation
import ImageCaptureCore

/// Deletes photos through Image Capture, Apple's supported way to do it: the
/// phone removes the photo from its library itself. Removing the files directly
/// would leave broken entries in the library. Image Capture only sees phones
/// connected by cable.
public final class ImageCaptureDeleter: NSObject, PhotoDeleter, ICDeviceBrowserDelegate, ICCameraDeviceDelegate, @unchecked Sendable {
    private let phoneID: String
    private var browser: ICDeviceBrowser?
    private var camera: ICCameraDevice?
    private var files: [PhoneFile] = []
    private var finish: ((Error?) -> Void)?
    private var asked = false
    private var isLocked = false
    private var dryRun = false
    private var found: [String] = []
    private static let locked = -9943

    public init(_ phone: PhoneInfo) {
        phoneID = phone.id
    }

    /// Blocks until the phone has answered. Call it off the main thread.
    /// It's one request for all of them, so it can't be stopped once it's sent.
    public func delete(_ files: [PhoneFile], done: @escaping (Int) throws -> Void) throws {
        removed = 0
        report = { try? done($0) }
        defer { report = nil }
        try run(files, dryRun: false)
    }
    private var removed = 0
    private var report: ((Int) -> Void)?

    /// Does everything except the deleting. Returns the names it would delete.
    func wouldDelete(_ files: [PhoneFile]) throws -> [String] {
        try run(files, dryRun: true)
        return found
    }

    private func run(_ files: [PhoneFile], dryRun: Bool) throws {
        precondition(!Thread.isMainThread)
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var error: Error? }
        let box = Box()
        DispatchQueue.main.async { [self] in
            self.files = files
            asked = false
            self.dryRun = dryRun
            found = []
            finish = { box.error = $0; done.signal() }
            let b = ICDeviceBrowser()
            b.delegate = self
            b.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
            browser = b
            b.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                if self?.camera == nil { self?.end(PhoneError.failed("Image Capture couldn't find the phone. Check the cable, unlock the phone, and if the Mac asks to let Camera Import use it, click Allow.")) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak self] in
                self?.end(PhoneError.failed(self?.isLocked == true ? "The phone stayed locked. Unlock it and import again." : "The phone took too long to answer."))
            }
        }
        done.wait()
        if let e = box.error { throw e }
    }

    private func end(_ error: Error?) {
        guard let f = finish else { return }
        finish = nil
        camera?.requestCloseSession()
        camera?.delegate = nil
        camera = nil
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        f(error)
    }

    public func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard camera == nil, let cam = device as? ICCameraDevice else { return }
        // The serial number is the phone's ID. Names won't do: two phones can
        // have the same one.
        guard Self.samePhone(device.serialNumberString ?? "", phoneID) else { return }
        camera = cam
        cam.delegate = self
        cam.mediaPresentation = .originalAssets         // else HEICs are listed as JPEGs
        cam.requestOpenSession()
    }

    /// Image Capture drops leading zeros inside the ID: 00001234-0ABC… for
    /// 00001234-00ABC….
    static func samePhone(_ a: String, _ b: String) -> Bool {
        let parts = { (s: String) in s.lowercased().split(separator: "-").map { $0.drop { $0 == "0" } } }
        return !parts(a).isEmpty && parts(a) == parts(b)
    }

    /// Which of the files Image Capture lists are the ones to delete. It uses its
    /// own folder names and may show a different name from the file's own, so
    /// match on either name and the exact size, and only where that points to
    /// one file on each side.
    static func match(_ wanted: [PhoneFile], _ listed: [(names: [String], size: Int64)]) -> [Int] {
        let key = { (name: String, size: Int64) in name.lowercased() + "\t" + String(size) }
        var at: [String: Set<Int>] = [:], count: [String: Int] = [:]
        for (i, f) in listed.enumerated() { for n in f.names { at[key(n, f.size), default: []].insert(i) } }
        for f in wanted { count[key(f.name, f.size), default: 0] += 1 }
        return Set(count.compactMap { k, n in n == 1 && at[k]?.count == 1 ? at[k]!.first : nil }).sorted()
    }

    public func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        guard !asked else { return }
        asked = true
        isLocked = false
        if device.iCloudPhotosEnabled {
            return end(PhoneError.failed("iCloud Photos is on, so the phone doesn't allow deleting from a computer."))
        }
        let listed = (device.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        let matches = Self.match(files, listed.map { (names: [$0.name, $0.originalFilename].compactMap { $0 }, size: Int64($0.fileSize)) })
            .map { listed[$0] }
        guard !matches.isEmpty else {
            return end(PhoneError.failed("Image Capture doesn't list these photos, so nothing was deleted."))
        }
        found = matches.map { $0.originalFilename ?? $0.name ?? "" }
        if dryRun { return end(nil) }
        _ = device.requestDeleteFiles(matches, deleteFailed: { _ in }, completion: { [weak self] _, error in
            DispatchQueue.main.async { self?.end(error) }
        })
    }

    public func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        guard let error else { return }
        // A locked phone refuses at first, then carries on once it's unlocked.
        if (error as NSError).code == Self.locked { isLocked = true } else { end(error) }
    }
    public func didRemove(_ device: ICDevice) { if device === camera { end(PhoneError.disconnected) } }
    public func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {}
    public func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}
    public func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    public func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        guard asked else { return }
        removed += items.count
        report?(min(removed, files.count))
    }
    public func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    public func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    public func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    public func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    public func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    public func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    public func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}
