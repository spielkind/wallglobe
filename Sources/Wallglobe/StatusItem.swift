import AppKit
import SwiftUI

/// The menu bar item. AppKit's own status item rather than SwiftUI's MenuBarExtra: it draws like every
/// other item (also in the full-screen menu bar and in menu bar managers such as Bartender), and it
/// can show a tooltip and a menu on right-click. Click: the gallery in a panel (`MenuPanel`); right-click or
/// ⌃-click: the menu.
final class StatusItemController: NSObject, NSWindowDelegate {
    private let store: WallpaperStore
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    /// The open gallery; created for each opening and released on closing: nothing of the UI stays in memory.
    private var panel: MenuPanel?
    private var controlClicks: Any?
    private var controlDown = false
    /// Opens the settings window (`AppDelegate.showSettings`).
    private let openSettings: () -> Void

    init(store: WallpaperStore, openSettings: @escaping () -> Void) {
        self.store = store
        self.openSettings = openSettings
        super.init()
        // The system-assigned autosave name stays: macOS and menu bar managers like Bartender remember an
        // item by it, and renaming it (as 0.2 did) leaves them a second, orphaned entry. Like other status
        // items there is no accessibility title either – VoiceOver reads the image description.
        if let button = item.button {
            #if WALLGLOBE_UI_TEST
                button.setAccessibilityIdentifier("gallery.status")
            #endif
            button.target = self
            button.action = #selector(clicked)
            // The panel opens on the press, the menu on the release: a menu shown while the button still
            // tracks the press takes the release, and the button then waits for it for good – the app took
            // no more Apple Events (quit, upgrades) until the next click
            button.sendAction(on: [.leftMouseDown, .leftMouseUp, .rightMouseUp])
            // AppKit can consume a Control-click for a contextual menu before the button gets its
            // mouse-up action. Handle this one gesture locally, outside the button's tracking loop.
            controlClicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                let handled = MainActor.assumeIsolated { self?.controlClick(event) == true }
                return handled ? nil : event
            }
        }
        // A save, open or share panel takes the focus; the gallery waits instead of closing,
        // and steps down to the normal window level so that it doesn't cover that panel – and takes the
        // keyboard back afterwards, so that a click elsewhere closes it again
        store.onHoldChange = { [weak self] hold in
            guard let self, let panel else { return }
            setLevel(panel)
            if !hold, panel.isVisible { panel.makeKey() }
        }
        update()
    }

    isolated deinit {
        if let controlClicks { NSEvent.removeMonitor(controlClicks) }
    }

    private func controlClick(_ event: NSEvent) -> Bool {
        guard let button = item.button, let window = button.window else { return false }
        let inside = event.window === window && button.bounds.contains(button.convert(event.locationInWindow, from: nil))
        if event.type == .leftMouseDown {
            controlDown = inside && event.modifierFlags.contains(.control)
            return controlDown
        }
        guard controlDown else { return false }
        controlDown = false
        guard inside else { return false }
        showMenuAfterClick()
        return true
    }

    /// Icon and tooltip follow the settings and the image on the desktop.
    private func update() {
        withObservationTracking {
            item.button?.image = Self.image(store.menuBarSymbol)
            item.button?.toolTip = store.applied.map { "Wallglobe – \($0.title)" } ?? "Wallglobe"
        } onChange: { [weak self] in
            Task { @MainActor in self?.update() }
        }
    }

    /// A template image with its own description: VoiceOver reads "Wallglobe", not the symbol's name.
    static func image(_ symbol: String) -> NSImage {
        if symbol == MenuBarSymbol.custom { return mountainMark }
        let image =
            NSImage(systemSymbolName: symbol, accessibilityDescription: "Wallglobe")
            ?? NSImage(systemSymbolName: "photo", accessibilityDescription: "Wallglobe")!
        image.isTemplate = true
        return image
    }

    private static let mountainMark: NSImage = {
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let cards = NSBezierPath(roundedRect: NSRect(x: 4, y: 1.5, width: 15, height: 12), xRadius: 2, yRadius: 2)
            cards.move(to: NSPoint(x: 2, y: 6))
            cards.line(to: NSPoint(x: 1, y: 12.7))
            cards.curve(to: NSPoint(x: 2.5, y: 15), controlPoint1: NSPoint(x: 0.8, y: 14), controlPoint2: NSPoint(x: 1.2, y: 14.8))
            cards.line(to: NSPoint(x: 13, y: 17))
            cards.lineWidth = 1.35
            cards.lineCapStyle = .round
            cards.stroke()
            let peaks = NSBezierPath()
            peaks.move(to: NSPoint(x: 4.5, y: 4.6))
            for (x, y): (CGFloat, CGFloat) in [(8.6, 8.8), (12, 5.4), (14, 7.4), (18.5, 3.1), (18, 2), (5, 2)] {
                peaks.line(to: NSPoint(x: x, y: y))
            }
            peaks.close()
            peaks.fill()
            NSBezierPath(ovalIn: NSRect(x: 13.4, y: 8.9, width: 3, height: 3)).fill()
            return true
        }
        image.accessibilityDescription = "Wallglobe"
        image.isTemplate = true
        return image
    }()

    @objc private func clicked() {
        // The click on this button – not an earlier event still current when VoiceOver, Voice Control or a
        // menu bar manager presses it
        let event = NSApp.currentEvent.flatMap { event in
            event.window === item.button?.window && ProcessInfo.processInfo.systemUptime - event.timestamp < 1 ? event : nil
        }
        let control = event?.modifierFlags.contains(.control) == true
        switch event?.type {
        case .rightMouseUp?:
            showMenuAfterClick()
        case .leftMouseUp?:
            if control {
                showMenuAfterClick()
            } else if panel != nil {
                // The button un-highlights itself when the click ends: highlighted again while the panel is open
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.panel != nil else { return }
                    self.item.button?.highlight(true)
                }
            }
        case .leftMouseDown? where control:
            return
        default:
            // The press, or VoiceOver and Voice Control, which press the button without a mouse event
            if panel != nil {
                closePanel()
            } else {
                showPanel()
            }
        }
    }

    /// Once the click's tracking has ended.
    private func showMenuAfterClick() {
        DispatchQueue.main.async { [weak self] in self?.showMenu() }
    }

    private func showPanel() {
        guard let button = item.button, let window = button.window else { return }
        let panel = MenuPanel(content: MenuView(openSettings: openSettings).environment(store))
        panel.galleryStore = store
        panel.delegate = self
        self.panel = panel
        setLevel(panel)
        panel.show(under: window.convertToScreen(button.convert(button.bounds, to: nil)), on: window.screen)
        watchLayout()
        highlight()
    }

    func closePanel() {
        panel?.close()
    }

    #if DEBUG
        /// For `--ui-check`, which clicks the button.
        var uiCheckButton: NSStatusBarButton? { item.button }
        var uiCheckPanel: NSPanel? { panel }

        func remove() { NSStatusBar.system.removeStatusItem(item) }
    #endif

    /// The button un-highlights itself when the click that opened the panel ends: again once that's over.
    private func highlight() {
        item.button?.highlight(true)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panel != nil else { return }
            self.item.button?.highlight(true)
        }
    }

    /// It closes when it loses the keyboard – a click elsewhere, another app, another menu bar item – except
    /// while a panel of Wallglobe's own (save, choose folder) holds it open.
    func windowDidResignKey(_ notification: Notification) {
        guard store.holdingUI == 0 else { return }
        closePanel()
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? MenuPanel) === panel else { return }
        panel = nil
        layoutObservers.forEach {
            NotificationCenter.default.removeObserver($0)
            NSWorkspace.shared.notificationCenter.removeObserver($0)
        }
        layoutObservers = []
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        item.button?.highlight(false)
    }

    /// A click outside Wallglobe closes it too – also on an empty part of the menu bar or the desktop, which
    /// doesn't take the keyboard from it.
    private var outsideClicks: Any?

    /// It hangs from where the icon was: closed when the displays change or another Space comes up (not when
    /// the icon moves – a menu bar manager like Bartender moves a hidden icon in and out for the click).
    private var layoutObservers: [NSObjectProtocol] = []

    private func watchLayout() {
        let close: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.store.holdingUI == 0 else { return }
                self.closePanel()
            }
        }
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] event in
            // Screen coordinates: events of other apps have no window here
            let location = event.locationInWindow
            // The monitor's thread isn't documented (NSEvent.h: "delivered asynchronously"): to the main actor
            Task { @MainActor in
                // A press on the icon arrives here as well (the menu bar delivers it through the system) –
                // the icon's own action closes the panel
                guard let self, self.store.holdingUI == 0, !self.iconContains(location) else { return }
                self.closePanel()
            }
        }
        layoutObservers = [
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: close),
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: close),
        ]
    }

    private func iconContains(_ point: NSPoint) -> Bool {
        guard let button = item.button, let window = button.window else { return false }
        return window.convertToScreen(button.convert(button.bounds, to: nil)).contains(point)
    }

    /// One level above the menu bar's own windows, where menus put theirs – menu bar managers like Bartender
    /// take a window at the menu bar's level for a menu bar item. While a save or open panel of its own is
    /// up, at the normal level below that panel.
    private func setLevel(_ window: NSWindow) {
        let level: NSWindow.Level = store.holdingUI > 0 ? .normal : .popUpMenu
        if window.level != level { window.level = level }
    }

    private func showMenu() {
        closePanel()
        store.updateShownWallpapers()
        let menu = NSMenu()
        menu.autoenablesItems = false  // the items' enabled state is set here, not by AppKit
        if let applied = store.applied {
            let title = NSMenuItem(title: applied.title, action: nil, keyEquivalent: "")
            title.isEnabled = false
            menu.addItem(title)
            let favorite = store.isFavorite(applied)
            menu.addItem(
                action(
                    favorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites"),
                    symbol: favorite ? "star.slash" : "star"
                ) { [store] in store.toggleFavorite(applied) })
            menu.addItem(.separator())
        }
        menu.addItem(action(String(localized: "Image of the Day"), symbol: "sun.max") { [store] in Task { await store.applyNewest() } })
        menu.addItem(action(String(localized: "Random Wallpaper"), symbol: "shuffle") { [store] in Task { await store.applyRandom() } })
        let refresh = action(String(localized: "Refresh Now"), symbol: "arrow.clockwise") { [store] in store.refresh(force: true) }
        refresh.isEnabled = !store.refreshing
        menu.addItem(refresh)
        menu.addItem(.separator())
        menu.addItem(
            action(String(localized: "Settings…"), symbol: "gearshape") { [weak self] in
                // Once the menu's tracking has ended
                DispatchQueue.main.async { self?.openSettings() }
            })
        menu.addItem(action(String(localized: "Quit Wallglobe"), symbol: "power", key: "q") { NSApp.terminate(nil) })
        // Shown like the menu of any other status item, then detached again so a click opens the gallery
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    private func action(_ title: String, symbol: String, key: String = "", _ handler: @escaping @MainActor () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(runMenuItem), keyEquivalent: key)
        item.target = self
        item.representedObject = MenuHandler(run: handler)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return item
    }

    @objc private func runMenuItem(_ sender: NSMenuItem) {
        (sender.representedObject as? MenuHandler)?.run()
    }
}

private final class MenuHandler {
    let run: @MainActor () -> Void
    init(run: @escaping @MainActor () -> Void) { self.run = run }
}
