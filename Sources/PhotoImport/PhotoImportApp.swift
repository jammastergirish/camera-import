import SwiftUI
import GraphiteEmber
import AppKit

@main
struct PhotoImportApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var state = AppState()

    init() {
        AppArtwork.writeIconsetIfRequested()
    }

    var body: some Scene {
        Window("iOS Photo Import", id: "home") {
            HomeView()
                .environmentObject(state)
                .onAppear { appDelegate.state = state }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var state: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.applicationIconImage = AppArtwork.appIcon()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quitting mid-import stops after the current piece, so no half-copied file is left behind.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state, state.isBusy else { return .terminateNow }
        state.stop { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}
