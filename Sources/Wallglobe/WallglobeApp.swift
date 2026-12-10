import SwiftUI

@main
struct WallglobeApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuView().environment(delegate.store)
        } label: {
            Image(nsImage: Self.menuBarImage(delegate.store.menuBarSymbol))
        }
        .menuBarExtraStyle(.window)
    }
}

extension WallglobeApp {
    /// SwiftUI names the status item after the SF Symbol ("Photo", "Mountains", …) and ignores
    /// accessibility labels. An image with its own description keeps the name "Wallglobe" – for
    /// VoiceOver and for menu bar managers like Bartender, which recognise items by that name.
    static func menuBarImage(_ symbol: String) -> NSImage {
        let image =
            NSImage(systemSymbolName: symbol, accessibilityDescription: "Wallglobe")
            ?? NSImage(systemSymbolName: "photo", accessibilityDescription: "Wallglobe")!
        image.isTemplate = true
        return image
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
