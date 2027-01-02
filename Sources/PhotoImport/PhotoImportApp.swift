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
        Window("Camera Import", id: "home") {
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

    /// Closing the window quits, unless the app is there to keep copying.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { state?.autoCopy != true }

    /// Quitting mid-import stops after the current piece, so no half-copied file is left behind.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state, state.isAnyBusy else { return .terminateNow }
        state.stopAll { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}
