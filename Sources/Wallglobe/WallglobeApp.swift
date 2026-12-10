import AppIntents
import SwiftUI

@main
struct WallglobeApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    // The UI lives in the status item's popover and the reopen window (both AppKit-hosted, see
    // AppDelegate); SwiftUI only needs a scene, which this one never shows on its own.
    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                // ⌘, and "Settings…" in the app menu (visible with the Dock icon) open the real settings
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { delegate.showSettings() }
                        .keyboardShortcut(",")
                }
            }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store: WallpaperStore = {
        #if DEBUG
            if let request = Snapshot.request { return Snapshot.makeStore(request) }
        #endif
        // A bare executable (`swift run`) has no bundle identifier and isn't the installed app: it runs on
        // temporary settings and folders and never changes the desktop or the login item
        return Bundle.main.bundleIdentifier == nil ? .temporary(name: "unbundled") : WallpaperStore()
    }()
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
        if Bundle.main.bundleIdentifier != nil {
            statusItem = StatusItemController(store: store)
        } else {
            // A bare executable (`swift run`, a debug build) has no bundle identifier: menu bar managers
            // would remember its status item as another app's for good. It shows the window instead.
            showWindow()
        }
        store.start()
    }

    /// A favorites change waiting for the favorites file to be read again is made first (for up to 5 s).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard store.waitingFavoriteChanges > 0 else { return .terminateNow }
        Task {
            let deadline = ContinuousClock.now + .seconds(5)
            while store.waitingFavoriteChanges > 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        // History, favorites, archive and the record of Wallglobe's files are saved in the background; the
        // last saves must not be lost
        Library.waitForPendingWrites()
        OwnedFiles.waitForPendingWrites()
        store.removeTemporaryData()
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

    /// In the popover when it is open, otherwise in the window.
    func showSettings() {
        if let statusItem, statusItem.isPopoverShown { statusItem.showPopover(settings: true) } else { showWindow(settings: true) }
    }

    func showWindow(settings: Bool = false) {
        if let window, settings {
            window.contentViewController = NSHostingController(rootView: MenuView(showSettings: true).environment(store))
        }
        if window == nil {
            let content = NSHostingController(rootView: MenuView(showSettings: settings).environment(store))
            let window = MenuWindow(contentViewController: content)
            window.title = "Wallglobe"
            // Shown on the current Space, also next to a full-screen app, instead of switching Spaces
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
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
        guard let window, window.attachedSheet == nil, NSApp.modalWindow == nil, store.holdingUI == 0 else { return }
        window.close()
    }

    /// Nothing of the window is kept once it's closed.
    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

/// The reopen window closes with Esc, like the popover.
private final class MenuWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { close() }
}
