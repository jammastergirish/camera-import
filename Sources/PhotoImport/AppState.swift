import SwiftUI
import AppKit
import PhotoImportCore
import QuickLookThumbnailing

@MainActor
final class AppState: ObservableObject {
    enum Status: Equatable {
        case idle, opening, importing, stopping
    }

    /// Trying it on a folder keeps its settings apart from the real ones.
    private static let store = UserDefaults.standard.string(forKey: "demoPhone") == nil
        ? UserDefaults.standard : UserDefaults(suiteName: "com.photoimport.demo")!

    @Published private(set) var phones: [PhoneInfo] = []
    @Published var selectedID: String?
    /// An import that's running. Each device can have one, all at the same time.
    struct Job {
        let phone: PhoneInfo            // as it was when it started
        let automatic: Bool
        var library: String?            // what an automatic one is copying
        var status = Status.opening
        var progress = ImportProgress()
        var bytesPerSecond: Double = 0
        var startedCopying: Date?
        var importer: Importer?
        let keepAwake: NSObjectProtocol
    }
    @Published private var jobs: [String: Job] = [:]      // by device ID
    private var job: Job? { phone.flatMap { jobs[$0.id] } }
    /// How the last import from each phone or camera went, since the app opened.
    struct Outcome {
        var result: ImportResult?
        var failure: String?
        var notDeleting: String?        // why it wasn't going to delete anything, if it wasn't
        var thumbnails: [Thumbnail] = []
    }
    @Published private var outcomes: [String: Outcome] = [:]
    private var lastID = ""             // the one imported from most recently
    /// For the phone on show. Once everything's unplugged, the last one used.
    var outcome: Outcome { outcomes[phone?.id ?? lastID] ?? Outcome() }
    /// These are for the device on show.
    var status: Status { job?.status ?? .idle }
    var progress: ImportProgress { job?.progress ?? ImportProgress() }
    var bytesPerSecond: Double { job?.bytesPerSecond ?? 0 }
    @Published private(set) var folder: URL

    /// Whether to delete, for each phone that's been ticked or unticked.
    @Published private var deleteChoices = AppState.store.dictionary(forKey: "deleteByPhone") as? [String: Bool] ?? [:] {
        didSet { AppState.store.set(deleteChoices, forKey: "deleteByPhone") }
    }
    /// The first phone this Mac imported from. Delete starts ticked for this one
    /// only, so that plugging in someone else's never puts their photos at risk.
    @Published private var mainPhone = AppState.store.string(forKey: "mainPhone") {
        didSet { AppState.store.set(mainPhone, forKey: "mainPhone") }
    }
    /// Cards that have been ticked or unticked, as "camera ID/card type".
    @Published private var cardChoices = AppState.store.dictionary(forKey: "cards") as? [String: Bool] ?? [:] {
        didSet { AppState.store.set(cardChoices, forKey: "cards") }
    }
    /// What sort of card each one is, where the Mac couldn't tell and had to ask.
    @Published private var cardTypes = AppState.store.dictionary(forKey: "cardTypes") as? [String: String] ?? [:] {
        didSet { AppState.store.set(cardTypes, forKey: "cardTypes") }
    }
    /// The name of each phone's folder.
    private var folderNames = AppState.store.dictionary(forKey: "folderNames") as? [String: String] ?? [:] {
        didSet { if folderNames != oldValue { AppState.store.set(folderNames, forKey: "folderNames") } }
    }
    @Published private(set) var catalogs: [LightroomCatalog] = []
    @Published var skipLightroom = AppState.store.bool(forKey: "skipLightroom") {
        didSet { AppState.store.set(skipLightroom, forKey: "skipLightroom"); lookAgain() }
    }
    @Published private var catalogsOff = Set(AppState.store.stringArray(forKey: "catalogsOff") ?? []) {
        didSet { AppState.store.set(Array(catalogsOff), forKey: "catalogsOff"); lookAgain() }
    }

    /// Whether to keep copying new photos while the phone is on Wi-Fi.
    @Published var autoCopy = AppState.store.bool(forKey: "autoCopy") {
        didSet {
            AppState.store.set(autoCopy, forKey: "autoCopy")
            autoCopyChanged()
        }
    }
    /// How the automatic copying is going, for one phone.
    struct Watch {
        var next = Date.distantPast
        var seenLibrary: String?        // nothing new in this version of it
        var lastChecked: Date?
        var failed = false
        var copied = 0                  // files, since the app opened
    }
    @Published private var watches: [String: Watch] = [:]
    @Published private var checkingID: String?
    private var catalogsLoaded = false
    private var noNap: NSObjectProtocol?

    struct Thumbnail: Identifiable {
        let url: URL
        let image: NSImage
        var id: URL { url }
    }

    private var whenStopped: (() -> Void)?
    private var demoPhones: [PhoneInfo] = []
    private let demoFolders: [String: URL]       // by phone ID; empty when it's for real

    init() {
        let saved = AppState.store.string(forKey: "folder").map { URL(fileURLWithPath: $0, isDirectory: true) }
        let pictures = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        let now = pictures.appendingPathComponent("Imported", isDirectory: true)
        // Its name before the app could import from cameras. Lightroom may be
        // using the photos in it, so it's left for its owner to rename.
        let before = pictures.appendingPathComponent("Imported from iOS", isDirectory: true)
        let exists = { (u: URL) in FileManager.default.fileExists(atPath: u.path) }
        folder = saved ?? (exists(before) && !exists(now) ? before : now)
        // Developer check: `open -n CameraImport.app --args -demoPhone <folder> -demoDestination <folder>`
        // imports from a folder on this Mac instead of a phone. `-demoWiFi YES`
        // pretends it's on Wi-Fi, and `-checkEvery 5` looks for new photos more often.
        if let source = AppState.store.string(forKey: "demoPhone"),
           let destination = AppState.store.string(forKey: "demoDestination") {
            // `-demoPhone2`, `-demoName2` and `-demo2WiFi` add another.
            var folders = ["demo": URL(fileURLWithPath: source, isDirectory: true)]
            folder = URL(fileURLWithPath: destination, isDirectory: true)
            var found = [PhoneInfo(id: "demo", name: AppState.store.string(forKey: "demoName") ?? "Test folder, not a phone",
                                   byCable: !AppState.store.bool(forKey: "demoWiFi"))]
            if let second = AppState.store.string(forKey: "demoPhone2") {
                folders["demo2"] = URL(fileURLWithPath: second, isDirectory: true)
                found.append(PhoneInfo(id: "demo2", name: AppState.store.string(forKey: "demoName2") ?? "Second test folder",
                                       byCable: !AppState.store.bool(forKey: "demo2WiFi")))
            }
            // `-demoCard` and `-demoCard2` are folders laid out like a camera's cards.
            let cards = [("demoCard", "CFexpress"), ("demoCard2", "SD")].compactMap { key, type in
                AppState.store.string(forKey: key).map { (URL(fileURLWithPath: $0, isDirectory: true), AppState.store.bool(forKey: "demoUnknown") ? nil : type as String?) }
            }
            found += Cameras.from(folders: cards)
            demoFolders = folders
            demoPhones = found
            // `-demoCanon http://127.0.0.1:8080/ccapi` is a pretend camera on Wi-Fi.
            if let u = AppState.store.string(forKey: "demoCanon").flatMap(URL.init(string:)) { CanonWiFi.shared.add(u) }
            phones = found + CanonWiFi.shared.available()
            noteMainPhone()
        } else {
            demoFolders = [:]
        }
        Task { await watchForPhones() }
        if demoFolders.isEmpty { Task { await searchForCameras() } }
        autoCopyChanged()
        Task {
            catalogs = await Task.detached { LightroomCatalog.find() }.value
            catalogsLoaded = true
        }
    }

    var phone: PhoneInfo? {
        let p = phones.first { $0.id == selectedID } ?? phones.first
        return p.map { jobs[$0.id]?.phone ?? $0 }
    }
    var onWiFi: Bool { phone.map { !$0.byCable } ?? false }
    /// The setting for the phone on show.
    var deleteAfter: Bool {
        get { phone.map(wantsDelete) ?? false }
        set { if let phone { deleteChoices[phone.id] = newValue } }
    }
    private func wantsDelete(_ p: PhoneInfo) -> Bool {
        deleteChoices[p.id] ?? (p.id == mainPhone && AppState.store.object(forKey: "deleteAfter") as? Bool ?? true)
    }
    /// Apple only allows deleting by cable. Cameras allow it over Wi-Fi too.
    var canDelete: Bool { phone.map { $0.byCable || $0.isCamera } ?? true }
    var willDelete: Bool { deleteAfter && canDelete }
    /// Copying new photos by itself, so there's nothing to start by hand.
    /// With Delete ticked there is, as copying by itself never deletes.
    var isWatching: Bool { isAutomaticallyCopied && !willDelete }
    var isAutomaticallyCopied: Bool { phone.map(copiesByItself) ?? false }
    /// Cameras aren't paired like phones are, so one has to be imported from by
    /// hand before it's trusted.
    private func copiesByItself(_ p: PhoneInfo) -> Bool {
        autoCopy && !p.byCable && (!p.isCamera || knownCameras.contains(p.id) && p.cards.contains { isOn($0, in: p) })
    }
    @Published private var knownCameras = Set(AppState.store.stringArray(forKey: "knownCameras") ?? []) {
        didSet { AppState.store.set(Array(knownCameras), forKey: "knownCameras") }
    }
    var kind: String { phone?.kind ?? "iPhone" }
    var isBusy: Bool { job != nil }
    /// True while the device on show is being copied from without anyone pressing the button.
    var startedByItself: Bool { job?.automatic ?? false }
    var isAnyBusy: Bool { !jobs.isEmpty }
    func isBusy(_ p: PhoneInfo) -> Bool { jobs[p.id] != nil }
    /// How far a device's import has got, for its row in the list.
    func summary(_ p: PhoneInfo) -> String? {
        guard let j = jobs[p.id] else { return nil }
        let share = j.progress.bytesTotal > 0 ? " \(Int(Double(j.progress.bytesDone) / Double(j.progress.bytesTotal) * 100))%" : ""
        switch j.progress.phase {
        case _ where j.status == .stopping: return "Stopping"
        case .listing: return "Looking"
        case .copying: return "Copying" + share
        case .checking: return "Checking" + share
        case .deleting: return "Deleting"
        }
    }

    private var watch: Watch { phone.flatMap { watches[$0.id] } ?? Watch() }
    var lastChecked: Date? { watch.lastChecked }
    var checkFailed: Bool { watch.failed }
    var copiedByItself: Int { watch.copied }
    var isChecking: Bool { checkingID != nil && checkingID == phone?.id }

    private func noteMainPhone() {
        let phones = phones.filter { !$0.isCamera }
        guard mainPhone == nil, !phones.isEmpty else { return }
        // With several to choose from, leave Delete off for all of them.
        mainPhone = PhoneFolders.firstPhone(dataFolder: dataFolder) ?? (phones.count == 1 ? phones[0].id : "")
    }

    // MARK: Cards

    func type(of c: CardInfo) -> String? { c.type ?? cardTypes[c.id] }
    func setType(of c: CardInfo, _ type: String) { cardTypes[c.id] = type }

    /// The faster type of card starts ticked. The SD card in a camera that takes
    /// both starts unticked, as it's usually the backup.
    func isOn(_ c: CardInfo, in camera: PhoneInfo) -> Bool {
        guard let type = type(of: c) else { return false }
        if let chosen = cardChoices[camera.id + "/" + type] { return chosen }
        if type == "SD" && Cameras.takeBoth.contains(camera.name) { return false }
        return type == camera.cards.compactMap(self.type).sorted().first
    }
    func usesCard(_ c: CardInfo, in camera: PhoneInfo) -> Binding<Bool> {
        Binding(get: { self.isOn(c, in: camera) }, set: { on in
            guard let type = self.type(of: c) else { return }
            self.cardChoices[camera.id + "/" + type] = on
            self.watches[camera.id] = nil       // look at the newly ticked card
        })
    }
    /// Whether there's anything to import from.
    var isReady: Bool { phone.map { p in !p.isCamera || p.cards.contains { isOn($0, in: p) } } ?? false }

    /// Where a phone's photos go: a folder named after it, in `folder`. Nil if
    /// the phone hasn't said what it's called.
    private func folder(for p: PhoneInfo) -> URL? {
        if p.nameKnown { folderNames[p.id] = PhoneFolders.name(for: p.isCamera ? p.name.replacing(#/^Canon (?=EOS)/#, with: "") : p.name, id: p.id, taken: folderNames) }
        return folderNames[p.id].map { folder.appendingPathComponent($0, isDirectory: true) }
    }

    private func watchForPhones() async {
        while !Task.isCancelled {
            await lookForDevices()          // even while importing from something else
            if catalogsLoaded {
                for p in phones where copiesByItself(p) && !isBusy(p) && Date() >= watches[p.id, default: Watch()].next {
                    await checkForNew(p)
                }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Everything that's been imported from, by ID: "iPhone", "iPad" or "camera", a
    /// tab, and its name. Before this was kept, the folder names say which those were.
    @Published private var remembered = AppState.store.dictionary(forKey: "remembered") as? [String: String]
        ?? (AppState.store.dictionary(forKey: "folderNames") as? [String: String] ?? [:]).reduce(into: [:]) { all, f in
            let isCamera = f.key.hasPrefix("camera:")
            all[f.key] = isCamera ? "camera\t" + Cameras.model(of: f.key) : "iPhone\t" + f.value
        } {
        didSet { AppState.store.set(remembered, forKey: "remembered") }
    }

    struct Missing: Identifiable { let id, kind, name, hint: String }

    /// The ones that aren't here now.
    var missing: [Missing] {
        remembered.compactMap { id, about in
            let parts = about.split(separator: "\t", maxSplits: 1).map(String.init)
            // A camera that's still connecting hasn't given its full ID yet.
            guard parts.count == 2, !phones.contains(where: { $0.id == id || $0.isCamera && !$0.nameKnown && $0.name == parts[1] }) else { return nil }
            let hint = parts[0] != "camera" ? "Plug it in, or unlock it on the same Wi-Fi."
                : knownCameras.contains(id) ? "Turn it on, then choose Connect in its Camera Control API menu." : "Put its card in a reader."
            return Missing(id: id, kind: parts[0], name: parts[1], hint: hint)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }
    /// It won't be listed while it's away until it's imported from again. Nor will a
    /// camera be copied from by itself. What's been imported is still remembered.
    func forget(_ id: String) { remembered[id] = nil; knownCameras.remove(id) }

    private func lookForDevices() async {
        let demo = demoFolders.isEmpty ? nil : demoPhones
        let now = await Task.detached(priority: .utility) {
            Cameras.merge(demo ?? AFCPhone.available() + Cameras.available(), CanonWiFi.shared.available())
        }.value
        // One that's being imported from stays on show until that's finished.
        let all = now + jobs.values.map(\.phone).filter { p in !now.contains { $0.id == p.id } }.sorted { $0.name < $1.name }
        guard all != phones else { return }
        // Keep the same one on show when another turns up, so the button can't change
        // what it's for just before it's pressed.
        if selectedID == nil { selectedID = phone?.id }
        phones = all
        noteMainPhone()
    }

    private func searchForCameras() async {
        CanonWiFi.shared.addresses = AppState.store.stringArray(forKey: "cameraAddresses") ?? []
        while !Task.isCancelled {
            // A camera does one thing at a time, so don't interrupt one that's sending photos.
            if !jobs.values.contains(where: { $0.phone.canon != nil }) {
                await Task.detached(priority: .utility) { CanonWiFi.shared.search() }.value
                AppState.store.set(CanonWiFi.shared.addresses, forKey: "cameraAddresses")
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    @Published private(set) var loggingIn = false
    @Published private(set) var loginFailed = false

    func logIn(_ p: PhoneInfo, user: String, password: String) {
        guard let uuid = p.canon, !loggingIn else { return }
        loggingIn = true
        loginFailed = false
        Task {
            await Task.detached { CanonWiFi.shared.setLogin(uuid, user: user, password: password) }.value
            await lookForDevices()
            loggingIn = false
            let after = phones.first { $0.canon == uuid }
            loginFailed = after?.needsPassword ?? true
            if !loginFailed { selectedID = after?.id }
        }
    }

    // MARK: Copying automatically

    private static let checkEvery = AppState.store.object(forKey: "checkEvery") == nil ? 60 : AppState.store.double(forKey: "checkEvery")

    private func lookAgain() {
        for id in watches.keys { watches[id]!.seenLibrary = nil; watches[id]!.next = .distantPast; watches[id]!.failed = false }
    }

    private func autoCopyChanged() {
        lookAgain()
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
    private func checkForNew(_ phone: PhoneInfo) async {
        guard checkingID == nil, !isBusy(phone) else { return }
        checkingID = phone.id
        defer { checkingID = nil }
        let seen = watches[phone.id]?.seenLibrary, demo = demoFolders[phone.id], dataFolder = dataFolder, skipping = catalogsToSkip
        let target = folder(for: phone), cards = phone.cards.filter { isOn($0, in: phone) }
        let found: (library: String, new: Int)? = await Task.detached(priority: .utility) {
            try? { () throws -> (String, Int) in
                guard let target else { throw PhoneError.disconnected }
                let sources = try phone.isCamera ? cards.map { try Cameras.source($0, in: phone, fresh: false) } : [Self.open(phone, demo)]
                let library = try sources.map(Importer.libraryVersion).joined(separator: " ")
                if library == seen { return (library, 0) }
                return (library, try sources.reduce(0) { n, source in
                    try n + Importer(phone: source, folder: target, dataFolder: dataFolder, skipping: skipping).countNew()
                })
            }()
        }.value
        var w = watches[phone.id] ?? Watch()
        w.next = Date().addingTimeInterval(Self.checkEvery)
        w.failed = found == nil
        if found != nil { w.lastChecked = Date() }
        // Things may have changed while it was looking.
        let same = autoCopy && !isBusy(phone) && target == folder(for: phone)
            && phones.contains { $0.id == phone.id && !$0.byCable }
        if same, found?.new == 0 { w.seenLibrary = found?.library }
        watches[phone.id] = w
        if same, let found, found.new > 0 {
            start(phone, automatic: true, library: found.library)
        }
    }

    private nonisolated static func open(_ phone: PhoneInfo, _ demo: URL?) throws -> PhoneSource {
        try demo.map { FolderPhone(root: $0, name: phone.name) } ?? AFCPhone(phone)
    }

    private func checkNow() {
        guard let phone else { return }
        watches[phone.id, default: Watch()].seenLibrary = nil
        watches[phone.id]!.next = .distantPast       // in case another phone is being checked
        Task { await checkForNew(phone) }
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
    /// Its name is the app's old one, so that nobody loses their list.
    var dataFolder: URL {
        !demoFolders.isEmpty ? folder.appendingPathExtension("data")
            : URL.applicationSupportDirectory.appendingPathComponent("Photo Import", isDirectory: true)
    }

    // MARK: Importing

    func toggle() {
        if isBusy { stop() } else if isWatching { checkNow() } else if let phone, isReady { start(phone) }
    }

    /// An automatic import only ever copies.
    func start(_ phone: PhoneInfo, again: Bool = false, automatic: Bool = false, library: String? = nil) {
        guard jobs[phone.id] == nil, whenStopped == nil else { return }
        guard let folder = folder(for: phone) else {
            lastID = phone.id
            outcomes[phone.id] = Outcome(failure: "The \(phone.kind) isn't answering. Unlock it and try again.")
            return
        }
        let id = phone.id
        if phone.isCamera && !automatic && !phone.byCable { knownCameras.insert(phone.id) }
        if phone.nameKnown { remembered[phone.id] = phone.kind + "\t" + phone.name }
        lastID = id
        outcomes[id] = Outcome()
        strips[id] = Strip()
        let keepAwake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Importing photos")
        jobs[id] = Job(phone: phone, automatic: automatic, library: library, keepAwake: keepAwake)
        let demo = demoFolders[phone.id], dataFolder = dataFolder
        let cards = phone.cards.filter { isOn($0, in: phone) }
        let canDelete = phone.byCable || phone.isCamera, willDelete = wantsDelete(phone) && canDelete
        let deleting = willDelete && !automatic
        nonisolated(unsafe) let deleter: PhotoDeleter? = deleting && demo == nil && !phone.isCamera ? ImageCaptureDeleter(phone) : nil
        outcomes[phone.id]?.notDeleting = willDelete || automatic ? nil : !canDelete
            ? "Nothing was deleted, because the \(phone.kind) is on Wi-Fi. To delete, plug it in and import again."
            : "Nothing was deleted, because Delete wasn't ticked. To delete, tick it and import again."
        let skipping = catalogsToSkip

        // The phone calls block, so they get a thread of their own.
        let thread = Thread { [weak self] in
            let outcome: Result<ImportResult, Error> = Result {
                let sources: [(PhoneSource, PhotoDeleter?)] = try phone.isCamera
                    ? cards.map { (try Cameras.source($0, in: phone), deleting ? try Cameras.deleter($0, in: phone) : nil) }
                    : [(Self.open(phone, demo), deleter)]
                var total = ImportResult()
                for (source, deleter) in sources where !total.cancelled {
                    let importer = Importer(phone: source, folder: folder, dataFolder: dataFolder, again: again,
                                            deleter: deleter, skipping: skipping) { p in
                        DispatchQueue.main.async { self?.update(id, p) }
                    }
                    DispatchQueue.main.sync { self?.began(id, importer) }
                    total.add(try importer.run())
                }
                return total
            }
            DispatchQueue.main.async { self?.ended(id, outcome) }
        }
        thread.stackSize = 4 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Stops importing from the device on show.
    private func stop() { if let phone { stop(phone.id) } }
    private func stop(_ id: String) {
        guard jobs[id] != nil else { return }
        jobs[id]!.status = .stopping
        jobs[id]!.importer?.cancel()
    }
    /// Stops them all, then calls `then`.
    func stopAll(then: @escaping () -> Void) {
        guard isAnyBusy else { return then() }
        whenStopped = then
        jobs.keys.forEach(stop)
    }

    private func began(_ id: String, _ i: Importer) {
        guard let status = jobs[id]?.status else { return i.cancel() }
        jobs[id]!.importer = i
        if status == .stopping { i.cancel() } else { jobs[id]!.status = .importing }
    }

    private func update(_ id: String, _ p: ImportProgress) {
        guard var j = jobs[id] else { return }
        if p.phase != j.progress.phase { j.startedCopying = nil; j.bytesPerSecond = 0 }
        j.progress = p
        if p.phase == .copying || p.phase == .checking {
            if let s = j.startedCopying {
                let t = Date().timeIntervalSince(s)
                if t > 1 { j.bytesPerSecond = Double(p.bytesDone) / t }
            } else { j.startedCopying = Date() }
        }
        jobs[id] = j
        strips[id, default: Strip()].recent = p.recentPhotos
        showThumbnails(id)
    }

    private func ended(_ id: String, _ outcome: Result<ImportResult, Error>) {
        guard let j = jobs.removeValue(forKey: id) else { return }
        let isAutomatic = j.automatic
        var w = watches[id] ?? Watch()
        Cameras.forget()
        ProcessInfo.processInfo.endActivity(j.keepAwake)
        switch outcome {
        case .success(let r):
            outcomes[id, default: Outcome()].result = r
            if isAutomatic { w.copied += r.copied }
            // After Stop, wait for another new photo before starting again.
            if isAutomatic && (r.complete || r.cancelled) { w.seenLibrary = j.library }
        case .failure(let e):
            if isAutomatic { w.failed = true } else { outcomes[id, default: Outcome()].failure = e.localizedDescription }
        }
        w.next = Date().addingTimeInterval(Self.checkEvery)
        watches[id] = w
        guard jobs.isEmpty else { return }
        whenStopped?()
        whenStopped = nil
    }

    // MARK: Thumbnails

    /// What's needed to make one device's strip of thumbnails.
    private struct Strip {
        var recent: [URL] = []
        var making = Set<URL>()
        var tried = Set<URL>()          // some files, like voice memos, have no picture
    }
    private var strips: [String: Strip] = [:]

    /// Keeps the strip showing the photos just copied, newest first. Made in memory;
    /// nothing is written to the import folder.
    private func showThumbnails(_ id: String) {
        for url in strips[id]?.recent ?? [] where strips[id]!.making.count < 4 && strips[id]!.tried.insert(url).inserted {
            strips[id]!.making.insert(url)
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 56, height: 56), scale: 2, representationTypes: .thumbnail)
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] rep, _ in
                let image = rep?.nsImage
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.strips[id]?.making.remove(url)
                    let recent = self.strips[id]?.recent ?? []
                    if let image, recent.contains(url) {
                        let place = Dictionary(recent.enumerated().map { ($1, $0) }) { a, _ in a }
                        let others = self.outcomes[id]?.thumbnails ?? []
                        self.outcomes[id]?.thumbnails = Array(([Thumbnail(url: url, image: image)] + others)
                            .sorted { place[$0.url, default: .max] < place[$1.url, default: .max] }
                            .prefix(200))
                    }
                    self.showThumbnails(id)     // any that had to wait their turn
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
        if demoFolders.isEmpty { AppState.store.set(u.path, forKey: "folder") }
    }

    func revealFolder() {
        let mine = phone.flatMap { folder(for: $0) }
        let first = [mine, folder].compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
        NSWorkspace.shared.open(first ?? folder.deletingLastPathComponent())
    }
}
