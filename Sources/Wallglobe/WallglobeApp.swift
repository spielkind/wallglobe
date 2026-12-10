import AppIntents
import SwiftUI

@main
struct WallglobeApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    // The UI lives in the status item's popover and the reopen window (both AppKit-hosted, see
    // AppDelegate); SwiftUI only needs a scene, which this one never shows on its own.
    var body: some Scene {
        Settings { EmptyView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    #if DEBUG
        let store = Snapshot.isRequested ? Snapshot.makeStore() : WallpaperStore()
    #else
        let store = WallpaperStore()
    #endif
    private var statusItem: StatusItemController?

    override init() {
        super.init()
        let store = store
        AppDependencyManager.shared.add(dependency: store)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
            if Snapshot.runIfRequested(store) { return }
        #endif
        statusItem = StatusItemController(store: store)
        store.start()
    }

    /// A menu bar app keeps running when its popover or window closes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Opening the running app again (Spotlight, Finder, Launchpad) shows the menu in a window – useful
    /// when the menu bar icon is hidden behind the notch or by a menu bar manager.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    private var window: NSWindow?

    private func showWindow() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: MenuView().environment(store)))
            window.title = "Wallglobe"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// Like the popover, the window goes away when you click elsewhere – it's a menu, not a document.
    func windowDidResignKey(_ notification: Notification) {
        // Not while a sheet or panel of its own (save, choose folder) is in front
        guard let window, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        window.close()
    }

    /// Nothing of the window is kept once it's closed.
    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}
