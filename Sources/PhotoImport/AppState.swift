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
    @Published private(set) var thumbnails: [Thumbnail] = []

    /// On unless it's been unticked. Only counts by cable: see `willDelete`.
    @Published var deleteAfter = UserDefaults.standard.object(forKey: "deleteAfter") as? Bool ?? true {
        didSet { UserDefaults.standard.set(deleteAfter, forKey: "deleteAfter") }
    }
    @Published private(set) var catalogs: [LightroomCatalog] = []
    @Published var skipLightroom = UserDefaults.standard.bool(forKey: "skipLightroom") {
        didSet { UserDefaults.standard.set(skipLightroom, forKey: "skipLightroom"); seenLibrary = nil }
    }
    @Published private var catalogsOff = Set(UserDefaults.standard.stringArray(forKey: "catalogsOff") ?? []) {
        didSet { UserDefaults.standard.set(Array(catalogsOff), forKey: "catalogsOff"); seenLibrary = nil }
    }

    /// Whether to keep copying new photos while the phone is on Wi-Fi.
    @Published var autoCopy = UserDefaults.standard.bool(forKey: "autoCopy") {
        didSet {
            UserDefaults.standard.set(autoCopy, forKey: "autoCopy")
            autoCopyChanged()
        }
    }
    @Published private(set) var lastChecked: Date?
    @Published private(set) var checkFailed = false
    private var catalogsLoaded = false
    private var nextCheck = Date.distantPast
    private var seenLibrary: String?             // nothing new in this version of it
    private var copyingLibrary: String?          // set while an automatic import runs
    private var isAutomatic = false
    private var noNap: NSObjectProtocol?

    struct Thumbnail: Identifiable {
        let url: URL
        let image: NSImage
        var id: URL { url }
    }

    private var importer: Importer?
    /// Why the last import wasn't going to delete anything, if it wasn't.
    @Published private(set) var notDeleting: String?
    private var startedCopying: Date?
    private var whenStopped: (() -> Void)?
    private var keepAwake: NSObjectProtocol?
    private let demoFolder: URL?

    init() {
        let saved = UserDefaults.standard.string(forKey: "folder").map { URL(fileURLWithPath: $0, isDirectory: true) }
        folder = saved ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Imported from iOS", isDirectory: true)
        // Developer check: `open -n iOSPhotoImport.app --args -demoPhone <folder> -demoDestination <folder>`
        // imports from a folder on this Mac instead of a phone. `-demoWiFi YES`
        // pretends it's on Wi-Fi, and `-checkEvery 5` looks for new photos more often.
        if let source = UserDefaults.standard.string(forKey: "demoPhone"),
           let destination = UserDefaults.standard.string(forKey: "demoDestination") {
            demoFolder = URL(fileURLWithPath: source, isDirectory: true)
            folder = URL(fileURLWithPath: destination, isDirectory: true)
            phones = [PhoneInfo(id: "demo", name: UserDefaults.standard.string(forKey: "demoName") ?? "Test folder, not a phone",
                                 byCable: !UserDefaults.standard.bool(forKey: "demoWiFi"))]
        } else {
            demoFolder = nil
        }
        Task { await watchForPhones() }
        autoCopyChanged()
        Task {
            catalogs = await Task.detached { LightroomCatalog.find() }.value
            catalogsLoaded = true
        }
    }

    var phone: PhoneInfo? { phones.first { $0.id == selectedID } ?? phones.first }
    var onWiFi: Bool { phone.map { !$0.byCable } ?? false }
    /// Apple only allows deleting by cable.
    var willDelete: Bool { deleteAfter && !onWiFi }
    var kind: String { phone?.kind ?? "iPhone" }
    var isBusy: Bool { [.opening, .importing, .stopping].contains(status) }

    private func watchForPhones() async {
        while !Task.isCancelled {
            if !isBusy {
                if demoFolder == nil {
                    let now = await Task.detached(priority: .utility) { AFCPhone.available() }.value
                    if now != phones { phones = now }
                }
                if autoCopy && onWiFi && !isBusy && catalogsLoaded && Date() >= nextCheck { await checkForNew() }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    // MARK: Copying automatically

    private static let checkEvery = UserDefaults.standard.object(forKey: "checkEvery") == nil ? 60 : UserDefaults.standard.double(forKey: "checkEvery")

    private func autoCopyChanged() {
        seenLibrary = nil
        nextCheck = .distantPast
        checkFailed = false
        // Without this macOS slows the app down when its window is hidden. The
        // Mac can still go to sleep.
        if autoCopy && noNap == nil {
            noNap = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching for new photos")
        } else if !autoCopy, let n = noNap {
            ProcessInfo.processInfo.endActivity(n)
            noNap = nil
        }
    }

    /// Looks for new photos without showing anything, and imports if there are
    /// any. The phone often doesn't answer while it's asleep, so failing is
    /// normal: it just tries again later.
    private func checkForNew() async {
        guard let phone else { return }
        let seen = seenLibrary, demo = demoFolder, folder = folder, dataFolder = dataFolder, skipping = catalogsToSkip
        let found: (library: String, new: Int)? = await Task.detached(priority: .utility) {
            try? { () throws -> (String, Int) in
                let source = try Self.open(phone, demo)
                let library = try Importer.libraryVersion(source)
                if library == seen { return (library, 0) }
                return (library, try Importer(phone: source, folder: folder, dataFolder: dataFolder, skipping: skipping).countNew())
            }()
        }.value
        nextCheck = Date().addingTimeInterval(Self.checkEvery)
        checkFailed = found == nil
        guard let found else { return }
        lastChecked = Date()
        // Things may have changed while it was looking.
        guard autoCopy, onWiFi, !isBusy, self.phone?.id == phone.id, self.folder == folder else { return }
        if found.new == 0 { seenLibrary = found.library } else {
            copyingLibrary = found.library
            start(automatic: true)
        }
    }

    private nonisolated static func open(_ phone: PhoneInfo, _ demo: URL?) throws -> PhoneSource {
        try demo.map { FolderPhone(root: $0, name: phone.name) } ?? AFCPhone(phone)
    }

    private var catalogsToSkip: [LightroomCatalog] {
        skipLightroom ? catalogs.filter { !catalogsOff.contains($0.id) } : []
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

    /// An automatic import only ever copies.
    func start(again: Bool = false, automatic: Bool = false) {
        guard !isBusy, let phone else { return }
        isAutomatic = automatic
        status = .opening
        result = nil
        thumbnails = []
        progress = ImportProgress()
        startedCopying = nil
        bytesPerSecond = 0
        keepAwake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Importing photos")
        let folder = folder, demo = demoFolder, dataFolder = dataFolder
        nonisolated(unsafe) let deleter: PhotoDeleter? = willDelete && !automatic && demo == nil ? ImageCaptureDeleter(phone) : nil
        notDeleting = willDelete || automatic ? nil : onWiFi
            ? "Nothing was deleted, because the \(kind) is on Wi-Fi. To delete, plug it in and import again."
            : "Nothing was deleted, because Delete wasn't ticked. To delete, tick it and import again."
        let skipping = catalogsToSkip

        // The phone calls block, so they get a thread of their own.
        let thread = Thread { [weak self] in
            let outcome: Result<ImportResult, Error> = Result {
                let source = try Self.open(phone, demo)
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
            // After Stop, wait for another new photo before starting again.
            if isAutomatic && (r.complete || r.cancelled) { seenLibrary = copyingLibrary }
        case .failure(let e):
            if isAutomatic { status = .idle; checkFailed = true } else { status = .failed(e.localizedDescription) }
        }
        nextCheck = Date().addingTimeInterval(Self.checkEvery)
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
        autoCopyChanged()
        if demoFolder == nil { UserDefaults.standard.set(u.path, forKey: "folder") }
    }

    func revealFolder() {
        let exists = FileManager.default.fileExists(atPath: folder.path)
        NSWorkspace.shared.open(exists ? folder : folder.deletingLastPathComponent())
    }
}
