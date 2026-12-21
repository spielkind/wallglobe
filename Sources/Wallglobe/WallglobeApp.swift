import AppIntents
import SwiftUI

@main
struct WallglobeApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    // The UI lives in the status item's panel (`MenuPanel`), the reopen window and the settings window (all
    // AppKit-hosted, see AppDelegate); SwiftUI only needs a scene, which this one never shows on its own.
    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                // ⌘, and "Settings…" in the app menu (visible with the Dock icon) open the settings window
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { delegate.showSettings() }
                        .keyboardShortcut(",")
                }
            }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store: WallpaperStore = {
        #if WALLGLOBE_UI_TEST
            return UITestHost.makeStore()
        #else
            #if DEBUG
                if let request = Snapshot.request { return Snapshot.makeStore(request) }
                if UICheck.isRequested { return .temporary(name: "ui-check") }
            #endif
            // A bare executable has no bundle identifier. Never use real settings or change the desktop there.
            return Bundle.main.bundleIdentifier == nil ? .temporary(name: "unbundled") : .live()
        #endif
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
            if UICheck.isRequested {
                UICheck.run(store) { [weak self] in
                    self?.showSettings()
                    return self?.settingsWindow
                }
                return
            }
        #endif
        if Bundle.main.bundleIdentifier != nil {
            statusItem = StatusItemController(store: store) { [weak self] in self?.showSettings() }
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
        store.stop()
        store.removeTemporaryData()
    }

    /// A menu bar app keeps running when its panel or window closes.
    func applicationDidBecomeActive(_ notification: Notification) { DockIcon.appBecameActive() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Opening the running app again (Spotlight, Finder, Launchpad) shows the menu in a window – useful
    /// when the menu bar icon is hidden behind the notch or by a menu bar manager.
    /// With the settings window open, that comes to the front instead.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let settingsWindow, settingsWindow.isVisible {
            NSApp.activate()
            settingsWindow.makeKeyAndOrderFront(nil)
        } else {
            showWindow()
        }
        return false
    }

    private var window: NSWindow?
    private var settingsWindow: SettingsWindow?

    /// From ⌘, in the app menu, the gallery panel, the reopen window and the right-click menu. The window is
    /// created once and kept; it is centered on the screen in use when it first opens.
    func showSettings() {
        statusItem?.closePanel()
        let window = settingsWindow ?? SettingsWindow(store: store)
        settingsWindow = window
        // The login item may have been approved in System Settings meanwhile
        store.checkLoginItem()
        // From the gallery panel or the menu bar icon's menu Wallglobe isn't the active app, and the
        // cooperative activate() is declined then: the window would open behind the active app's windows
        NSApp.activate(ignoringOtherApps: true)
        window.open()
    }

    /// The gallery in a window, for when the menu bar icon can't be reached.
    func showWindow() {
        if window == nil {
            let content = NSHostingController(rootView: MenuView { [weak self] in self?.showSettings() }.environment(store))
            let window = MenuWindow(contentViewController: content)
            window.galleryStore = store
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

    /// Like the gallery panel, the window goes away when you click elsewhere – it's a menu, not a document.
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

/// The reopen window closes with Esc, like the gallery panel.
private final class MenuWindow: NSWindow {
    weak var galleryStore: WallpaperStore?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow, galleryStore?.handleSaveShortcut(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { close() }
}

/// The settings in an ordinary window, as the HIG asks for – not SwiftUI's Settings scene, which opens
/// behind other apps for an app without a Dock icon. Unlike the menu it stays open when another window
/// becomes key; Esc and ⌘W close it.
final class SettingsWindow: NSWindow {
    convenience init(store: WallpaperStore) {
        self.init(
            contentRect: NSRect(x: 0, y: 0, width: SettingsView.width, height: 640), styleMask: [.titled, .closable], backing: .buffered,
            defer: false)
        let content = NSHostingController(rootView: SettingsView { [weak self] in self?.fit(height: $0) }.environment(store))
        // The window sets its own size. A grouped Form is a scroll view that takes the height it is given:
        // letting it size the window (`.preferredContentSize`) ended in an endless layout loop.
        content.sizingOptions = []
        contentViewController = content
        setContentSize(NSSize(width: SettingsView.width, height: 640))
        title = String(localized: "Wallglobe Settings")
        // Shown on the current Space, also next to a full-screen app, instead of switching Spaces
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        // Moved to another screen, or the screen's size or arrangement changed
        let center = NotificationCenter.default
        let refit: @Sendable (Notification) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.fit() } }
        observers = [
            center.addObserver(forName: NSWindow.didChangeScreenNotification, object: self, queue: .main, using: refit),
            center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: refit),
        ]
    }

    /// The height of the rows the form reported last.
    private var measuredHeight: CGFloat?
    /// Opening for the first time: transparent until the window has its height, then centered.
    private var revealing = false
    private var observers: [NSObjectProtocol] = []

    /// Shows the window. The first time centered on the screen in use once it is as tall as its rows – until
    /// then it is transparent, so it doesn't visibly grow; later where it was, fitted again.
    func open() {
        guard measuredHeight == nil, !revealing, !isVisible else {
            makeKeyAndOrderFront(nil)
            fit()
            return
        }
        if let visible = NSScreen.main?.visibleFrame {
            setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2))
        } else {
            center()
        }
        revealing = true
        alphaValue = 0
        makeKeyAndOrderFront(nil)
        // Shown anyway if no height arrives
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.reveal() }
    }

    private func reveal() {
        guard revealing else { return }
        revealing = false
        alphaValue = 1
    }

    /// As tall as the rows (e.g. "Rotate through" only while rotating). Outside of the layout pass that
    /// reported the height.
    private func fit(height: CGFloat) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            measuredHeight = height
            fit()
            reveal()
        }
    }

    /// Up to the screen's height, then the form scrolls. The top edge stays in place (while revealing, the
    /// window stays centered), and the whole window stays on its screen, below the menu bar.
    private func fit() {
        guard let measuredHeight, let visible = (screen ?? NSScreen.main)?.visibleFrame.insetBy(dx: 20, dy: 20) else { return }
        let target = min(measuredHeight.rounded(.up), visible.height - (frame.height - contentLayoutRect.height))
        guard target > 0 else { return }
        var rect = frameRect(forContentRect: NSRect(x: 0, y: 0, width: SettingsView.width, height: target))
        rect.origin =
            revealing
            ? NSPoint(x: visible.midX - rect.width / 2, y: visible.midY - rect.height / 2)
            : NSPoint(x: frame.minX, y: frame.maxY - rect.height)
        rect.origin.x = max(min(rect.minX, visible.maxX - rect.width), visible.minX)
        rect.origin.y = max(min(rect.minY, visible.maxY - rect.height), visible.minY)
        if rect != frame { setFrame(rect, display: true) }
    }

    override func cancelOperation(_ sender: Any?) { performClose(sender) }

    /// ⌘W also without the app menu (no Dock icon) – only while this window is key, never for the gallery.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Only these: Caps Lock or the Fn key don't change the shortcut
        let command = event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
        // With Caps Lock the character is "W"
        if isKeyWindow, command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
