import SwiftUI

@main
struct WallglobeApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra("Wallglobe", systemImage: delegate.store.menuBarSymbol) {
            MenuView().environment(delegate.store)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store = WallpaperStore()

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
            if Snapshot.runIfRequested(store) { return }
        #endif
        store.start()
    }

    /// Opening the running app again (Spotlight, Finder, Launchpad) shows the menu in a window –
    /// useful when the menu bar icon is hidden behind the notch or switched off in System Settings.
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

    /// Nothing of the window is kept once it's closed.
    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}
