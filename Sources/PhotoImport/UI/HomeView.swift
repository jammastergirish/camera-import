import SwiftUI
import AppKit
import GraphiteEmber
import PhotoImportCore

/// Main window: mono titlebar, the phone, the options, the import banner with
/// the latest photos, what happened, any files that need attention, footer.
struct HomeView: View {
    @EnvironmentObject var state: AppState
    @State private var user = ""
    @State private var password = ""

    var body: some View {
        VStack(spacing: 0) {
            // GraphiteEmber's WindowTitleBar, without its status badge.
            Text("CAMERA IMPORT")
                .font(.mono(12, weight: .medium))
                .tracking(0.8)
                .foregroundStyle(Theme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 30)
                .padding(.bottom, 12)
            Divider().overlay(Theme.divider)
            content
        }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)   // window hugs its content
        .background(Theme.windowBG)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            phoneCard
            optionsCard
            banner
            if !state.outcome.thumbnails.isEmpty { thumbnailStrip }
            if let message = state.outcome.failure { NoticeBanner(message) }

            if let r = state.outcome.result {
                resultCard(r)
                if r.onlyInCloud > 0 { cloudNotice(r.onlyInCloud) }
                if !r.problems.isEmpty { problemsTable(r.problems) }
            }
            footer
        }
        .padding(20)
    }

    // MARK: Phone

    /// Every phone and camera that's connected, each camera with its cards.
    private var phoneCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if state.phones.isEmpty && state.missing.isEmpty {
                HStack(spacing: 10) {
                    icon("iphone.slash", dim: true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("No phone, iPad or camera found").font(.system(size: 13)).foregroundStyle(Theme.textPrimary)
                        Text("Plug a phone in, unlock it, and tap Trust if it asks. Or put a card in a reader.")
                            .font(.system(size: 11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 10)
            }
            ForEach(Array(state.phones.enumerated()), id: \.element.id) { i, p in
                if i > 0 { Divider().overlay(Theme.divider) }
                deviceRow(p)
                ForEach(p.cards) { cardRow($0, in: p) }.disabled(state.isBusy(p))
                if p.needsPassword { loginRow(p) } else if p.isCamera && p.cards.isEmpty { note("Waiting for it to list its cards…") }
                if p.isCamera { Spacer().frame(height: 8) }
            }
            ForEach(Array(state.missing.enumerated()), id: \.element.id) { i, m in
                if i > 0 || !state.phones.isEmpty { Divider().overlay(Theme.divider) }
                missingRow(m)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.cardBG, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.fieldBorder, lineWidth: 1))
    }

    private func icon(_ name: String, dim: Bool) -> some View {
        Image(systemName: name).font(.system(size: 16))
            .foregroundStyle(dim ? Theme.textTertiary : Theme.emberText).frame(width: 22)
    }

    /// Click one to import from it. The settings below are for that one.
    private func deviceRow(_ p: PhoneInfo) -> some View {
        let chosen = p.id == state.phone?.id, several = state.phones.count > 1
        return Button { state.selectedID = p.id } label: {
            HStack(spacing: 10) {
                icon(p.isCamera ? "camera" : p.kind == "iPad" ? "ipad" : "iphone", dim: !chosen)
                Text(p.name).font(.system(size: 13, weight: several && chosen ? .semibold : .regular))
                    .foregroundStyle(chosen ? Theme.textPrimary : Theme.textSecondary).lineLimit(1)
                Spacer(minLength: 8)
                Text(state.summary(p) ?? (p.canon != nil && !p.byCable ? "Network" : !p.byCable ? "Wi-Fi" : p.isCamera ? "Card reader" : "Cable")).font(.mono(11))
                    .foregroundStyle(state.isBusy(p) ? Theme.emberText : Theme.monoFaint)
                if several {
                    Image(systemName: chosen ? "largecircle.fill.circle" : "circle").font(.system(size: 13))
                        .foregroundStyle(chosen ? Theme.ember : Theme.textTertiary)
                }
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func missingRow(_ m: AppState.Missing) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                icon(m.kind == "camera" ? "camera" : m.kind == "iPad" ? "ipad" : "iphone", dim: true)
                Text(m.name).font(.system(size: 13)).foregroundStyle(Theme.textTertiary).lineLimit(1)
                Spacer(minLength: 8)
                Text("Not connected").font(.mono(11)).foregroundStyle(Theme.monoFaint)
            }
            note(m.hint)
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .contextMenu { Button("Forget This \(m.kind == "camera" ? "Camera" : m.kind)") { state.forget(m.id) } }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true).padding(.leading, 32)
    }

    /// The user name and password set in the camera's Camera Control API menu.
    private func loginRow(_ p: PhoneInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("User name", text: $user)
                SecureField("Password", text: $password).onSubmit { logIn(p) }
                Button("Connect") { logIn(p) }.buttonStyle(EmberLinkButtonStyle())
                    .disabled(user.isEmpty || password.isEmpty || state.loggingIn)
            }
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12))
            .padding(.leading, 32)
            note(state.loggingIn ? "Connecting…" : state.loginFailed ? "The camera didn't accept that."
                 : "These are set in the camera, and kept in this Mac's keychain.")
        }
    }

    private func logIn(_ p: PhoneInfo) {
        state.logIn(p, user: user, password: password)
        password = ""
    }

    private func cardRow(_ c: CardInfo, in p: PhoneInfo) -> some View {
        HStack(spacing: 8) {
            if let type = state.type(of: c) {
                Toggle(type, isOn: state.usesCard(c, in: p)).toggleStyle(EmberCheckboxStyle(fontSize: 12))
            } else {
                Text("Which card is this?").font(.system(size: 12)).foregroundStyle(Theme.textPrimary)
                ForEach(["CFexpress", "SD"], id: \.self) { t in
                    Button(t) { state.setType(of: c, t) }.buttonStyle(EmberLinkButtonStyle())
                }
            }
            Spacer(minLength: 8)
            // Over Wi-Fi the camera counts files, so a RAW and its JPEG are two.
            Text("\(c.photos.formatted()) \(c.root.isFileURL ? "photo" : "file")\(c.photos == 1 ? "" : "s")").font(.mono(11)).foregroundStyle(Theme.monoFaint)
        }
        .padding(.leading, 32)
        .padding(.vertical, 4)
        .help(c.volume)
    }

    // MARK: Options

    private var optionsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            option("Delete from \(state.kind) after import",
                   Binding(get: { state.willDelete }, set: { state.deleteAfter = $0 }), note: deleteHint)
                .disabled(!state.canDelete)
                .opacity(state.canDelete ? 1 : 0.55)
            Divider().overlay(Theme.divider)
            option("Keep copying new photos over Wi-Fi", $state.autoCopy, note: autoCopyHint)
            Divider().overlay(Theme.divider)
            option("Skip photos already in Lightroom", $state.skipLightroom,
                   note: state.skipLightroom && state.catalogs.isEmpty ? "No Lightroom catalogs found on this Mac." : nil)
            if state.skipLightroom {
                ForEach(state.catalogs) { c in
                    Toggle(isOn: state.usesCatalog(c)) { Text(c.name).lineLimit(1).truncationMode(.middle) }
                        .toggleStyle(EmberCheckboxStyle(fontSize: 12))
                        .padding(.leading, 24)
                        .help((c.url.path as NSString).abbreviatingWithTildeInPath)
                }
            }
        }
        .disabled(state.isBusy)
        .opacity(state.isBusy ? 0.55 : 1)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.cardBG, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.fieldBorder, lineWidth: 1))
    }

    private func option(_ title: String, _ isOn: Binding<Bool>, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(title, isOn: isOn).toggleStyle(EmberCheckboxStyle())
            if let note {
                Text(note).font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 24)
            }
        }
    }

    private var autoCopyHint: String? {
        guard state.autoCopy else { return nil }
        if state.phone == nil { return "Waiting for your iPhone or iPad." }
        if state.phone?.isCamera == true && !state.isAutomaticallyCopied && state.onWiFi { return "For this camera, starts after you've imported from it once." }
        if !state.onWiFi { return "Paused while the \(state.kind) is \(state.phone?.isCamera == true ? "in a card reader" : "on a cable")." }
        return state.phones.count > 1 ? "Checks each device on Wi-Fi every minute while this app is open. Never deletes."
            : "Checks every minute while this app is open. Never deletes."
    }

    private var deleteHint: String? {
        if !state.canDelete { return "Apple only allows deleting by cable. Plug the \(state.kind) in to delete." }
        guard state.deleteAfter else { return nil }
        if state.startedByItself {
            return "Not this time. This import started by itself, and those only copy. To delete, press Import and delete when it's finished."
        }
        if state.phone?.isCamera == true {
            return "Permanent. Only from ticked cards, and only photos with an identical copy on this Mac."
        }
        return "Permanent: they skip Recently Deleted. Only photos with an identical copy on this Mac are deleted."
    }

    // MARK: Thumbnails

    /// Scrolls sideways, right up to the edges of the window.
    private var thumbnailStrip: some View {
        ScrollView(.horizontal) {
          HStack(spacing: 8) {
            ForEach(state.outcome.thumbnails) { t in
                Button { NSWorkspace.shared.activateFileViewerSelecting([t.url]) } label: {
                    Image(nsImage: t.image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.fieldBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(t.url.lastPathComponent)
                .accessibilityLabel(t.url.lastPathComponent)
            }
          }
          .padding(.horizontal, 20)
          .padding(.bottom, state.outcome.thumbnails.count > 5 ? 12 : 0)     // room for the scroll bar
        }
        .defaultScrollAnchor(.leading)
        .id(state.phone?.id)
        .frame(height: state.outcome.thumbnails.count > 5 ? 68 : 56)
        .padding(.horizontal, -20)
    }

    // MARK: Banner

    private var banner: some View {
        HStack(spacing: 16) {
            ImportButton(importing: state.isBusy, waiting: state.status == .stopping || state.isChecking && !state.isBusy,
                         enabled: state.isReady || state.isBusy, checks: state.isWatching, title: action) {
                state.toggle()
            }
            .keyboardShortcut("i", modifiers: .command)

            VStack(alignment: .leading, spacing: 5) {
                Text(headline)
                    .font(.mono(22, weight: .medium))
                    .foregroundStyle(state.isBusy ? .white : Theme.inverseText)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if state.isBusy && showsBar {
                    EmberBar(fraction: fraction)
                }
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.overlayDim)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(Theme.inversePanelBG, in: RoundedRectangle(cornerRadius: 10))
        // The whole panel works as the button, except that only the round
        // button stops an import.
        .contentShape(Rectangle())
        .onTapGesture { if !state.isBusy && !state.isChecking && state.isReady { state.toggle() } }
    }

    private var showsBar: Bool {
        let p = state.progress
        // An iPhone may not say how far it's got with deleting.
        return p.filesTotal > 0 && p.phase != .listing && (p.phase != .deleting || p.filesDone > 0)
    }

    private var fraction: Double {
        let p = state.progress
        if p.phase == .deleting { return Double(p.filesDone) / Double(max(1, p.filesTotal)) }
        return p.bytesTotal > 0 ? Double(p.bytesDone) / Double(p.bytesTotal) : Double(p.filesDone) / Double(max(1, p.filesTotal))
    }

    /// What pressing the button does when nothing is running.
    private var action: String {
        if state.isWatching { return "Check now" }
        return state.phone != nil && state.willDelete ? "Import and delete" : "Import all"
    }

    private var headline: String {
        let p = state.progress
        guard state.isBusy else {
            return state.isWatching ? "Watching for new photos" : action
        }
        switch p.phase {
        case .listing: return p.filesFound == 0 ? "Opening…" : p.filesFound.formatted()
        case .copying: return "\(p.filesDone.formatted()) / \(p.filesTotal.formatted())"
        case .checking: return "Checking \(min(p.filesDone + 1, p.filesTotal).formatted()) / \(p.filesTotal.formatted())"
        case .deleting: return p.filesDone == 0 ? "Deleting…" : "Deleting \(p.filesDone.formatted()) / \(p.filesTotal.formatted())"
        }
    }

    private var detail: String {
        let p = state.progress
        guard state.isBusy else {
            guard state.isWatching else { return "⌘I" }
            if state.isChecking { return "Checking…" }
            if state.checkFailed { return "The \(state.kind) isn't answering. Trying every minute." }
            guard let last = state.lastChecked else { return "Checking…" }
            return "Last checked at \(last.formatted(date: .omitted, time: .shortened)) · \(state.copiedByItself == 0 ? "nothing new" : "\(state.copiedByItself.formatted()) copied")"
        }
        if state.status == .stopping { return "Stopping…" }
        switch p.phase {
        case .listing: return p.filesFound == 0 ? "\(state.phone?.isCamera == true ? "Reading the card" : "Unlock the phone if it's locked")" : "files found so far"
        case .deleting: return state.phone?.isCamera == true ? state.onWiFi ? "Keep the camera on" : "Leave the card in" : "Keep the \(state.kind) unlocked"
        case .copying, .checking:
            guard state.bytesPerSecond > 0, p.bytesTotal > p.bytesDone else { return p.phase == .checking ? "Comparing with this Mac before deleting" : p.currentName }
            let left = Double(p.bytesTotal - p.bytesDone) / state.bytesPerSecond
            if p.phase == .checking { return "\(size(p.bytesDone)) of \(size(p.bytesTotal)) · \(Format.length(left)) left, then deletes" }
            return "\(size(p.bytesDone)) of \(size(p.bytesTotal)) · \(size(Int64(state.bytesPerSecond)))/s · \(Format.length(left)) left"
        }
    }

    // MARK: Result

    private func resultCard(_ r: ImportResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: r.complete ? "checkmark" : "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .bold))
                Text(verdict(r)).font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(r.complete ? Theme.successText : Theme.emberText)
            Divider().overlay(Theme.divider)
            line("Copied now", r.copied, r.copiedBytes)
            if r.inFolder > 0 { line("Already in folder", r.inFolder, nil) }
            if r.inLightroom > 0 { line("Already in Lightroom", r.inLightroom, nil) }
            if r.moved > 0 { line("Imported earlier, since moved", r.moved, nil) }
            line("Total on \(state.kind)", r.onPhone, r.onPhoneBytes)
            if r.deleted > 0 { line("Photos deleted from \(state.kind)", r.deleted, nil) }
            if let why = state.outcome.notDeleting, r.items > 0 {
                Text(why)
                    .font(.system(size: 11.5)).foregroundStyle(Theme.overlayDim).fixedSize(horizontal: false, vertical: true)
            }
            if let note = r.deleteNote {
                Text(note).font(.system(size: 11.5)).foregroundStyle(Theme.emberText).fixedSize(horizontal: false, vertical: true)
            }
            if r.copied == 0 && r.moved > 0 {
                Button("Copy them again") {
                    if let p = state.phone { state.start(p, again: true) }
                }
                    .buttonStyle(EmberLinkButtonStyle())
                    .help("Copies photos you imported before that are no longer in the import folder")
            }
        }
        .padding(12)
        .background(Theme.cardBG, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.fieldBorder, lineWidth: 1))
    }

    private func verdict(_ r: ImportResult) -> String {
        if r.complete { return "Nothing left to import." }
        if r.cancelled { return "Stopped. Import again to carry on from here." }
        return "\(r.problems.count) \(r.problems.count == 1 ? "thing needs" : "things need") attention."
    }

    private func line(_ label: String, _ count: Int, _ bytes: Int64?) -> some View {
        HStack {
            MonoLabel(text: label, size: 10.5, tracking: 0.9)
            Spacer()
            Text(count.formatted() + (bytes.map { " · " + size($0) } ?? ""))
                .font(.mono(11.5)).foregroundStyle(Theme.textSecondary)
        }
    }

    private func cloudNotice(_ n: Int) -> some View {
        NoticeBanner("\(n.formatted()) \(n == 1 ? "photo has" : "photos have") no full-size file on the phone, probably because only iCloud has it. To get \(n == 1 ? "it" : "them"), choose Download and Keep Originals in the phone's Photos settings, wait for it to finish, then import again.")
    }

    private func problemsTable(_ problems: [ImportProblem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            MonoLabel(text: "Needs attention", size: 11, tracking: 1.0)
            TableCard(problems, emptyMessage: "", maxRowsWithoutScroll: 4, scrollHeight: 200) { p in
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.path).font(.mono(11.5)).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
                    Text(p.reason).font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .textSelection(.enabled)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Button { state.chooseFolder() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder").font(.system(size: 11))
                    Text((state.folder.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                }
            }
            .disabled(state.isAnyBusy)
            .help("Choose where photos are saved")
            Button("Show") { state.revealFolder() }
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
        }
        .buttonStyle(GraphiteButtonStyle())
    }

    private func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
}
