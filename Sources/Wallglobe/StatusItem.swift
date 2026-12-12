import AppKit
import SwiftUI

/// The menu bar item. AppKit's own status item rather than SwiftUI's MenuBarExtra: it draws like every
/// other item (also in the full-screen menu bar and in menu bar managers such as Bartender), and it
/// can show a tooltip and a menu on right-click. Click: the popover; right-click or ⌃-click: the menu.
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let store: WallpaperStore
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private var closedAt: TimeInterval = 0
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
            button.target = self
            button.action = #selector(clicked)
            // The popover opens on the press, the menu on the release: a menu shown while the button still
            // tracks the press takes the release, and the button then waits for it for good – the app took
            // no more Apple Events (quit, upgrades) until the next click
            button.sendAction(on: [.leftMouseDown, .leftMouseUp, .rightMouseUp])
        }
        popover.behavior = .transient
        popover.delegate = self
        // A save or open panel or the Dock icon switch takes the focus; the popover waits instead of closing,
        // and steps down to the normal window level so that it doesn't cover its own panel
        store.onHoldChange = { [weak self] hold in
            guard let self else { return }
            popover.behavior = hold ? .applicationDefined : .transient
            setLevel(popover.contentViewController?.view.window)
        }
        update()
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
        let image =
            NSImage(systemSymbolName: symbol, accessibilityDescription: "Wallglobe")
            ?? NSImage(systemSymbolName: "photo", accessibilityDescription: "Wallglobe")!
        image.isTemplate = true
        return image
    }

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
            if control { showMenuAfterClick() }
        case .leftMouseDown? where control:
            return
        default:
            // The press, or VoiceOver and Voice Control, which press the button without a mouse event
            if popover.isShown {
                popover.performClose(nil)
            } else if event?.type == .leftMouseDown, ProcessInfo.processInfo.systemUptime - closedAt < 0.3 {
                // The press on the button closed it (a click outside the popover): it stays closed
                return
            } else {
                showPopover()
            }
        }
    }

    /// Once the click's tracking has ended.
    private func showMenuAfterClick() {
        DispatchQueue.main.async { [weak self] in self?.showMenu() }
    }

    private func showPopover() {
        guard let button = item.button else { return }
        // Created for each opening and released on closing: nothing of the UI stays in memory
        let controller = NSHostingController(rootView: MenuView(openSettings: openSettings).environment(store))
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        NSApp.activate()
        let anchor = anchor(under: button)
        // Before it shows: a click elsewhere during its opening closes it too
        watchClicksOutside()
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        setLevel(controller.view.window)
        controller.view.window?.makeKey()
        button.highlight(true)
    }

    #if DEBUG
        /// For `--ui-check`, which clicks the button.
        var uiCheckButton: NSStatusBarButton? { item.button }

        func remove() { NSStatusBar.system.removeStatusItem(item) }
    #endif

    /// Pointing at its own window rather than the button, the popover no longer closes by itself on a click
    /// elsewhere: a click in another app (or the desktop, or another menu bar item) closes it, as does Wallglobe
    /// going to the background – except while a panel of its own (save, choose folder) holds it open.
    private var outsideClicks: Any?
    private var resignObserver: NSObjectProtocol?
    private var menuObserver: NSObjectProtocol?
    private var ownMenuObservers: [NSObjectProtocol] = []
    private var layoutObservers: [NSObjectProtocol] = []
    /// A menu of Wallglobe's own is open or just opened (the system-wide notification comes later, for it too).
    private var ownMenuOpen = false
    private var ownMenuOpenedAt: TimeInterval = 0

    private func watchClicksOutside() {
        stopWatchingClicksOutside()
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeUnlessHeld() }
        }
        // A menu of another menu bar item or app opening (its clicks don't reach the monitor) – not one of
        // the popover's own menus
        menuObserver = DistributedNotificationCenter.default().addObserver(
            forName: .init("com.apple.HIToolbox.beginMenuTrackingNotification"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.ownMenuOpen, ProcessInfo.processInfo.systemUptime - self.ownMenuOpenedAt > 0.3 else { return }
                self.closeUnlessHeld()
            }
        }
        ownMenuObservers = [
            NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    self?.ownMenuOpen = true
                    self?.ownMenuOpenedAt = ProcessInfo.processInfo.systemUptime
                }
            },
            NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.ownMenuOpen = false }
            },
        ]
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeUnlessHeld() }
        }
        // It points at where the icon was: closed when the displays change or another Space comes up (not
        // when the icon moves – a menu bar manager like Bartender moves a hidden icon in and out for the click)
        let close: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.closeUnlessHeld() }
        }
        layoutObservers = [
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: close),
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: close),
        ]
    }

    private func stopWatchingClicksOutside() {
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        if let menuObserver { DistributedNotificationCenter.default().removeObserver(menuObserver) }
        menuObserver = nil
        ownMenuObservers.forEach { NotificationCenter.default.removeObserver($0) }
        ownMenuObservers = []
        layoutObservers.forEach {
            NotificationCenter.default.removeObserver($0)
            NSWorkspace.shared.notificationCenter.removeObserver($0)
        }
        layoutObservers = []
        ownMenuOpen = false
        outsideClicks = nil
        resignObserver = nil
    }

    private func closeUnlessHeld() {
        guard popover.isShown, store.holdingUI == 0 else { return }
        popover.performClose(nil)
    }

    /// What the popover points at: a transparent window of its own right under the menu bar item, not the
    /// item's button. A popover shown from the button takes part in the menu bar's presentation of the item,
    /// and menu bar managers like Bartender (on macOS 26) record that as another Wallglobe item for good.
    private lazy var anchorWindow: NSWindow = {
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        return window
    }()

    private func anchor(under button: NSStatusBarButton) -> NSView {
        guard let buttonWindow = button.window else { return button }
        let frame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        // The display the icon is on – also when the menu bar is hidden and the icon sits above the screen
        let screen =
            buttonWindow.screen ?? NSScreen.screens.first { $0.frame.minX <= frame.midX && frame.midX < $0.frame.maxX }
            ?? NSScreen.main
        guard let screen else { return button }
        // Its top edge at the bottom of the menu bar (taller with a notch), even while the bar is hidden
        let menuBar = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY)
        let top = min(frame.minY, screen.frame.maxY - menuBar)
        anchorWindow.setFrame(NSRect(x: frame.minX, y: top - 1, width: frame.width, height: 1), display: false)
        anchorWindow.orderFront(nil)
        return anchorWindow.contentView ?? button
    }

    func closePopover() {
        if popover.isShown { popover.close() }
    }

    /// AppKit puts the popover at the menu bar's own window level, and menu bar managers like Bartender
    /// take every window there for a menu bar item – the open popover showed up as a second Wallglobe
    /// icon. One level up, where SwiftUI's MenuBarExtra and menus put theirs; while a save or open panel
    /// of its own is up, at the normal level below it. Never at the status bar level.
    private func setLevel(_ window: NSWindow?) {
        guard let window else { return }
        let level: NSWindow.Level = store.holdingUI > 0 ? .normal : .popUpMenu
        if window.level != level { window.level = level }
    }

    /// Again once shown: the button un-highlights itself when the click (or menu) that opened it ends.
    func popoverDidShow(_ notification: Notification) {
        setLevel(popover.contentViewController?.view.window)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover.isShown else { return }
            self.item.button?.highlight(true)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        // A click right after closing may have shown it again already
        guard !popover.isShown else { return }
        closedAt = ProcessInfo.processInfo.systemUptime
        stopWatchingClicksOutside()
        anchorWindow.orderOut(nil)
        item.button?.highlight(false)
        popover.contentViewController = nil
    }

    private func showMenu() {
        if popover.isShown { popover.close() }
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
        // Shown like the menu of any other status item, then detached again so a click opens the popover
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
