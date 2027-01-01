import SwiftUI
import AppKit
import PhotoImportCore
import QuickLookThumbnailing

@MainActor
final class AppState: ObservableObject {
    enum Status: Equatable {
        case idle, opening, importing, stopping, finished
        case failed(String)
    }

    @Published private(set) var phones: [PhoneInfo] = []
    @Published var selectedID: String?
    @Published private(set) var status: Status = .idle
    @Published private(set) var progress = ImportProgress()
    @Published private(set) var result: ImportResult?
    @Published private(set) var bytesPerSecond: Double = 0
    @Published private(set) var folder: URL
    /// Set when photos were copied but couldn't be deleted for want of a cable.
    @Published private(set) var waitingForCable: String?
    @Published private(set) var thumbnails: [Thumbnail] = []

    /// Deleting can't be undone, so this starts off every time the app opens.
    @Published var deleteAfter = false
    @Published private(set) var catalogs: [LightroomCatalog] = []
    @Published var skipLightroom = UserDefaults.standard.bool(forKey: "skipLightroom") {
        didSet { UserDefaults.standard.set(skipLightroom, forKey: "skipLightroom") }
    }
    @Published private var catalogsOff = Set(UserDefaults.standard.stringArray(forKey: "catalogsOff") ?? []) {
        didSet { UserDefaults.standard.set(Array(catalogsOff), forKey: "catalogsOff") }
    }

    struct Thumbnail: Identifiable {
        let url: URL
        let image: NSImage
        var id: URL { url }
    }

    private var importer: Importer?
    private var deleting = false
    /// Whether Delete was ticked when the last import started.
    @Published private(set) var askedToDelete = false
    private var startedCopying: Date?
    private var whenStopped: (() -> Void)?
    private var keepAwake: NSObjectProtocol?
    private let demoFolder: URL?

    init() {
        let saved = UserDefaults.standard.string(forKey: "folder").map { URL(fileURLWithPath: $0, isDirectory: true) }
        folder = saved ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Imported from iOS", isDirectory: true)
        // Developer check: `open -n iOSPhotoImport.app --args -demoPhone <folder> -demoDestination <folder>`
        // imports from a folder on this Mac instead of a phone.
        if let source = UserDefaults.standard.string(forKey: "demoPhone"),
           let destination = UserDefaults.standard.string(forKey: "demoDestination") {
            demoFolder = URL(fileURLWithPath: source, isDirectory: true)
            folder = URL(fileURLWithPath: destination, isDirectory: true)
            phones = [PhoneInfo(id: "demo", name: UserDefaults.standard.string(forKey: "demoName") ?? "Test folder, not a phone", byCable: true)]
        } else {
            demoFolder = nil
            Task { await watchForPhones() }
        }
        Task { catalogs = await Task.detached { LightroomCatalog.find() }.value }
    }

    var phone: PhoneInfo? { phones.first { $0.id == selectedID } ?? phones.first }
    var kind: String { phone?.kind ?? "iPhone" }
    var isBusy: Bool { [.opening, .importing, .stopping].contains(status) }

    private func watchForPhones() async {
        while !Task.isCancelled {
            if !isBusy {
                let now = await Task.detached(priority: .utility) { AFCPhone.available() }.value
                if now != phones { phones = now }
                // Finish what was asked for over Wi-Fi once the cable is in.
                if let id = waitingForCable, deleteAfter, !isBusy, phone?.id == id, phone?.byCable == true { start() }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func usesCatalog(_ c: LightroomCatalog) -> Binding<Bool> {
        Binding(get: { !self.catalogsOff.contains(c.id) },
                set: { if $0 { self.catalogsOff.remove(c.id) } else { self.catalogsOff.insert(c.id) } })
    }

    /// Where the list of what's been imported is kept. Outside the import
    /// folder, so it stays put when the photos move to Lightroom.
    var dataFolder: URL {
        demoFolder != nil ? folder.appendingPathExtension("data")
            : URL.applicationSupportDirectory.appendingPathComponent("Photo Import", isDirectory: true)
    }

    // MARK: Importing

    func toggle() { isBusy ? stop() : start() }

    func start(again: Bool = false) {
        guard !isBusy, let phone else { return }
        status = .opening
        result = nil
        thumbnails = []
        waitingForCable = nil
        progress = ImportProgress()
        startedCopying = nil
        bytesPerSecond = 0
        keepAwake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Importing photos")
        let folder = folder, demo = demoFolder, dataFolder = dataFolder
        nonisolated(unsafe) let deleter: PhotoDeleter? = deleteAfter && phone.byCable && demo == nil ? ImageCaptureDeleter(phone) : nil
        deleting = deleter != nil
        askedToDelete = deleteAfter
        let skipping = skipLightroom ? catalogs.filter { !catalogsOff.contains($0.id) } : []

        // The phone calls block, so they get a thread of their own.
        let thread = Thread { [weak self] in
            let outcome: Result<ImportResult, Error> = Result {
                let source: PhoneSource = try demo.map { FolderPhone(root: $0, name: phone.name) } ?? AFCPhone(phone)
                let importer = Importer(phone: source, folder: folder, dataFolder: dataFolder, again: again,
                                        deleter: deleter, skipping: skipping) { p in
                    DispatchQueue.main.async { self?.update(p) }
                }
                DispatchQueue.main.sync { self?.began(importer) }
                return try importer.run()
            }
            DispatchQueue.main.async { self?.ended(outcome) }
        }
        thread.stackSize = 4 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func stop(then: (() -> Void)? = nil) {
        if let then { whenStopped = then }
        guard isBusy else { return }
        status = .stopping
        importer?.cancel()
    }

    private func began(_ i: Importer) {
        importer = i
        if status == .stopping { i.cancel() } else { status = .importing }
    }

    private func update(_ p: ImportProgress) {
        progress = p
        showThumbnails(p.recentPhotos)
        guard p.phase == .copying else { return }
        if let s = startedCopying {
            let t = Date().timeIntervalSince(s)
            if t > 1 { bytesPerSecond = Double(p.bytesDone) / t }
        } else { startedCopying = Date() }
    }

    private func ended(_ outcome: Result<ImportResult, Error>) {
        importer = nil
        keepAwake.map(ProcessInfo.processInfo.endActivity)
        keepAwake = nil
        switch outcome {
        case .success(let r):
            result = r
            status = .finished
            if deleteAfter && !deleting && !r.cancelled && r.items > 0 { waitingForCable = phone?.id }
        case .failure(let e): status = .failed(e.localizedDescription)
        }
        whenStopped?()
        whenStopped = nil
    }

    // MARK: Thumbnails

    private var making = Set<URL>()

    /// Keeps the strip showing the last few photos copied. Made in memory;
    /// nothing is written to the import folder.
    private func showThumbnails(_ urls: [URL]) {
        for url in urls where !making.contains(url) && !thumbnails.contains(where: { $0.url == url }) && making.count < 4 {
            making.insert(url)
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 56, height: 56), scale: 2, representationTypes: .thumbnail)
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] rep, _ in
                let image = rep?.nsImage
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.making.remove(url)
                    guard let image else { return }
                    let recent = self.progress.recentPhotos
                    self.thumbnails = Array(([Thumbnail(url: url, image: image)] + self.thumbnails)
                        .sorted { (recent.firstIndex(of: $0.url) ?? .max) < (recent.firstIndex(of: $1.url) ?? .max) }
                        .prefix(6))
                    self.showThumbnails(recent)     // any that had to wait their turn
                }
            }
        }
    }

    // MARK: Folder

    func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.directoryURL = folder
        p.prompt = "Import here"
        guard p.runModal() == .OK, let u = p.url else { return }
        folder = u
        if demoFolder == nil { UserDefaults.standard.set(u.path, forKey: "folder") }
    }

    func revealFolder() {
        let exists = FileManager.default.fileExists(atPath: folder.path)
        NSWorkspace.shared.open(exists ? folder : folder.deletingLastPathComponent())
    }
}
