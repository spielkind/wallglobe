import SwiftUI

extension View {
    /// Marks a menu button for `--ui-check` (debug builds); does nothing in release builds.
    func uiCheckTarget(_ name: String) -> some View {
        #if DEBUG
            onGeometryChange(for: CGRect.self) {
                $0.frame(in: .named(UICheck.space))
            } action: {
                UICheck.targets[name] = $0
            }
        #else
            self
        #endif
    }

    /// The window's whole content, which the frames of `uiCheckTarget` refer to.
    func uiCheckSpace() -> some View {
        #if DEBUG
            coordinateSpace(.named(UICheck.space))
        #else
            self
        #endif
    }
}

#if DEBUG
    /// Debug only: `swift run Wallglobe --ui-check` opens the settings window, clicks each menu button marked
    /// with `uiCheckTarget` like a user would and checks that its menu opens, has items and stays open until
    /// it's closed – unit tests and screenshots can't see a menu that closes as soon as it opens. Runs on
    /// temporary settings and folders and quits with 1 if a check failed. It creates no menu bar item, except
    /// with `CI` set, where it right-clicks one of its own.
    @MainActor enum UICheck {
        static let isRequested = CommandLine.arguments.contains("--ui-check")
        nonisolated static let space = "ui-check"
        /// The marked buttons and their frames in the window's content (top-left origin).
        static var targets: [String: CGRect] = [:]
        static let expected = ["Region", "Rotate"]

        static func run(_ store: WallpaperStore, openSettings: @escaping () -> NSWindow?) {
            NSApp.setActivationPolicy(.accessory)
            // Off the main thread: a menu that doesn't close blocks it, also for the main queue
            DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
                report("FAIL the check didn't finish within 120 s")
                exit(1)
            }
            Task {
                var failures = 0
                func fail(_ message: String) {
                    failures += 1
                    report("FAIL \(message)")
                }
                guard let window = openSettings() else {
                    fail("the settings window didn't open")
                    store.removeTemporaryData()
                    exit(1)
                }
                let deadline = ContinuousClock.now + .seconds(10)
                // Until the window has its height and the marked buttons stay where they are
                var last: [String: CGRect] = [:]
                while ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(500))
                    if window.alphaValue == 1, expected.allSatisfy({ targets[$0] != nil }), targets == last { break }
                    last = targets
                }
                for name in expected {
                    guard let frame = targets[name] else {
                        fail("\(name): no menu button found")
                        continue
                    }
                    // Once the previous menu is gone, as a user would click
                    try? await Task.sleep(for: .seconds(1))
                    window.makeKeyAndOrderFront(nil)
                    switch await openMenu(at: frame, in: window) {
                    case nil: fail("\(name): the menu didn't open")
                    case let menu? where menu.items == 0: fail("\(name): the menu has no items")
                    case let menu? where !menu.stayedOpen: fail("\(name): the menu closed by itself after \(menu.openFor)")
                    case let menu?: report("ok \(name): \(menu.items) items, stayed open")
                    }
                }
                if let message = await checkSavePanel() {
                    fail(message)
                } else {
                    report("ok save panel: comes to the front, holds the gallery, one at a time")
                }
                // CI only: a menu bar item on a developer's Mac would stay in menu bar managers like Bartender
                if ProcessInfo.processInfo.environment["CI"] != nil {
                    if let message = await checkGalleryPanel(store) {
                        fail(message)
                    } else {
                        report("ok gallery panel: opens below the menu bar, closes with Esc, the icon and on losing the keyboard")
                    }
                    if let message = await checkStatusItemMenu(store) {
                        fail(message)
                    } else {
                        report("ok status item menu: opens, app stays responsive")
                    }
                    if let message = await checkStatusItemMenu(store, control: true) {
                        fail("ctrl-click: " + message)
                    } else {
                        report("ok status item menu with ctrl-click: opens, no gallery")
                    }
                    if let message = await checkSharePicker(store) {
                        fail(message)
                    } else {
                        report("ok share picker: holds the gallery while up, released when the gallery closes")
                    }
                }
                store.removeTemporaryData()
                exit(failures == 0 ? 0 : 1)
            }
        }

        /// Clicks the menu bar item: the gallery has to open in its panel, entirely below the menu bar and on
        /// screen (menu bar managers like Bartender take a window of the app inside the menu bar for another
        /// of its items), and close with Esc, another click on the icon and when another window takes the keyboard.
        private static func checkGalleryPanel(_ store: WallpaperStore) async -> String? {
            let controller = StatusItemController(store: store) {}
            defer { controller.remove() }
            try? await Task.sleep(for: .seconds(1))
            guard let button = controller.uiCheckButton, let window = button.window else { return "gallery: no button" }
            func click() {
                let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                let time = ProcessInfo.processInfo.systemUptime
                let event = { (type: NSEvent.EventType, offset: TimeInterval) in
                    NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [], timestamp: time + offset, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
                }
                guard let down = event(.leftMouseDown, 0), let up = event(.leftMouseUp, 0.05) else { return }
                NSApp.postEvent(up, atStart: false)
                window.sendEvent(down)
            }
            click()
            try? await Task.sleep(for: .seconds(1.5))
            guard let panel = controller.uiCheckPanel, panel.isVisible else { return "gallery: the panel didn't open" }
            let screen = panel.screen ?? NSScreen.main
            if let screen {
                let menuBarBottom = screen.frame.maxY - max(NSStatusBar.system.thickness, screen.frame.maxY - screen.visibleFrame.maxY)
                if panel.frame.maxY > menuBarBottom { return "gallery: the panel reaches into the menu bar (\(panel.frame))" }
                if !screen.frame.contains(panel.frame) { return "gallery: the panel isn't entirely on screen (\(panel.frame))" }
            }
            if panel.frame.width < 100 || panel.frame.height < 100 { return "gallery: the panel has no size (\(panel.frame))" }
            // Esc as the keyboard sends it
            if let esc = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false, keyCode: 53)
            {
                panel.sendEvent(esc)
            }
            try? await Task.sleep(for: .seconds(0.5))
            if controller.uiCheckPanel != nil { return "gallery: Esc didn't close the panel" }
            click()
            try? await Task.sleep(for: .seconds(1.5))
            guard controller.uiCheckPanel?.isVisible == true else { return "gallery: the panel didn't open again" }
            // Another click on the icon closes it – and doesn't open it again
            click()
            try? await Task.sleep(for: .seconds(1.5))
            if controller.uiCheckPanel != nil { return "gallery: a click on the icon didn't close the panel" }
            click()
            try? await Task.sleep(for: .seconds(1.5))
            guard controller.uiCheckPanel?.isVisible == true else { return "gallery: the panel didn't open a third time" }
            let other = NSWindow(
                contentRect: NSRect(x: 200, y: 200, width: 200, height: 100), styleMask: .titled, backing: .buffered, defer: false)
            other.isReleasedWhenClosed = false
            other.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .seconds(0.5))
            other.close()
            return controller.uiCheckPanel == nil ? nil : "gallery: the panel stayed open when another window took the keyboard"
        }

        /// The save panel has to come to the front although Wallglobe isn't the active app (as from the gallery
        /// panel), hold the gallery while it is up, and a second request has to bring it forward instead of
        /// opening another one.
        private static func checkSavePanel() async -> String? {
            final class Holds { var values: [Bool] = [] }
            let holds = Holds()
            NSApp.deactivate()
            try? await Task.sleep(for: .seconds(1))
            let first = Task { await FilePanels.saveLocation(suggestedName: "check.jpg") { holds.values.append($0) } }
            func visiblePanels() -> [NSSavePanel] { NSApp.windows.compactMap { $0 as? NSSavePanel }.filter(\.isVisible) }
            let deadline = ContinuousClock.now + .seconds(10)
            while visiblePanels().isEmpty, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(200)) }
            guard let panel = visiblePanels().first else { return "save panel: didn't open" }
            defer { panel.cancel(nil) }
            if !NSApp.isActive { return "save panel: Wallglobe didn't come to the front, the panel is behind other apps" }
            if holds.values != [true] { return "save panel: the gallery isn't held while it is up (\(holds.values))" }
            let second = await FilePanels.saveLocation(suggestedName: "again.jpg") { holds.values.append($0) }
            if second != nil || visiblePanels().count != 1 || holds.values != [true] {
                return "save panel: a second request opened another panel"
            }
            panel.cancel(nil)
            if await first.value != nil { return "save panel: cancelled, but a location came back" }
            return holds.values == [true, false] ? nil : "save panel: the hold didn't end (\(holds.values))"
        }

        /// Right-clicks the menu bar item: its menu has to open, and once it's closed the click has to be over –
        /// a menu shown while the button still tracked the press left the app waiting for the release for good.
        /// The share picker, shown from the gallery panel, has to keep it open (it takes the keyboard from it),
        /// and closing the gallery has to end that hold.
        private static func checkSharePicker(_ store: WallpaperStore) async -> String? {
            let controller = StatusItemController(store: store) {}
            defer { controller.remove() }
            try? await Task.sleep(for: .seconds(1))
            guard let button = controller.uiCheckButton else { return "share: no button" }
            button.performClick(nil)  // VoiceOver's press: opens the gallery
            // Visible and sized (the panel gets its size once its content is laid out)
            guard await within(5, { controller.uiCheckPanel.map { $0.isVisible && $0.frame.width > 100 } ?? false }),
                let panel = controller.uiCheckPanel,
                let view = panel.contentView
            else { return "share: the gallery didn't open" }
            // A real (tiny) JPEG, like the images shared from the gallery
            let file = URL(filePath: NSTemporaryDirectory()).appending(path: "wallglobe-ui-check-\(UUID().uuidString).jpg")
            defer { try? FileManager.default.removeItem(at: file) }
            let pixels = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            guard let jpeg = pixels?.representation(using: .jpeg, properties: [:]), (try? jpeg.write(to: file)) != nil else {
                return "share: no file"
            }
            let before = Set(NSApp.windows.map(\.windowNumber))
            // The picker is a window of its own or a menu, depending on the system
            final class Menu { var tracking: NSMenu? }
            let menu = Menu()
            let menuBegan = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main)
            {
                note in
                nonisolated(unsafe) let tracked = note.object as? NSMenu
                MainActor.assumeIsolated { menu.tracking = tracked }
            }
            defer {
                NotificationCenter.default.removeObserver(menuBegan)
                menu.tracking?.cancelTracking()
            }
            func newWindows() -> [NSWindow] { NSApp.windows.filter { $0.isVisible && !before.contains($0.windowNumber) } }
            SharePicker.show(file, from: view, hold: store.hold)
            // The hold is taken before the picker shows: only a picker that is up tests it
            // (whether it takes the keyboard depends on the system: on CI runners the popover doesn't)
            let pickerUp = await within(10) { menu.tracking != nil || !newWindows().isEmpty }
            guard pickerUp else {
                let windows = newWindows().map { String(describing: type(of: $0)) }
                return "share: the picker didn't come up (new windows: \(windows), gallery key: \(panel.isKeyWindow))"
            }
            guard controller.uiCheckPanel?.isVisible == true, store.holdingUI == 1 else {
                return "share: the gallery closed or isn't held while the picker is up (hold \(store.holdingUI))"
            }
            controller.closePanel()
            return await within(5, { store.holdingUI == 0 })
                ? nil : "share: the hold didn't end when the gallery closed (\(store.holdingUI))"
        }

        /// Waits until the condition holds, at most `seconds`.
        private static func within(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !condition() {
                guard ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return true
        }

        /// `control`: a ctrl-click instead of the right-click, which opens the same menu.
        private static func checkStatusItemMenu(_ store: WallpaperStore, control: Bool = false) async -> String? {
            let controller = StatusItemController(store: store) {}
            defer { controller.remove() }
            try? await Task.sleep(for: .seconds(1))
            guard let button = controller.uiCheckButton, let window = button.window else { return "status item: no button" }
            let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            let state = Tracking()
            let begin = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) {
                note in
                nonisolated(unsafe) let menu = note.object as? NSMenu
                MainActor.assumeIsolated {
                    state.opened = OpenedMenu(items: menu?.items.count ?? 0)
                    let timer = Timer(timeInterval: hold, repeats: false) { _ in MainActor.assumeIsolated { menu?.cancelTracking() } }
                    RunLoop.main.add(timer, forMode: .common)
                    if let mode = RunLoop.main.currentMode { RunLoop.main.add(timer, forMode: mode) }
                }
            }
            defer { NotificationCenter.default.removeObserver(begin) }
            // A gallery that opens only until the menu closes it is still seen: closing it posts this
            let panelClosed = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) {
                note in
                let window = note.object as? NSWindow
                MainActor.assumeIsolated { if window is MenuPanel { state.galleryOpened = true } }
            }
            defer { NotificationCenter.default.removeObserver(panelClosed) }
            // Off the main thread: if the click never ends, the main thread is stuck in it
            let returned = ClickReturned()
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                guard !returned.value else { return }
                report("FAIL status item: the app is stuck in the right-click after its menu closed")
                exit(1)
            }
            let time = ProcessInfo.processInfo.systemUptime
            let event = { (type: NSEvent.EventType, offset: TimeInterval) in
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: control ? .control : [], timestamp: time + offset,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                    pressure: type == .rightMouseDown || type == .leftMouseDown ? 1 : 0)
            }
            let (downType, upType): (NSEvent.EventType, NSEvent.EventType) =
                control ? (.leftMouseDown, .leftMouseUp) : (.rightMouseDown, .rightMouseUp)
            guard let down = event(downType, 0), let up = event(upType, 0.05) else { return "status item: no events" }
            // What reaches the app, for the failure message
            final class Seen { var events: [String] = [] }
            let seen = Seen()
            let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp]) {
                event in
                seen.events.append("\(event.type.rawValue)\(event.modifierFlags.contains(.control) ? "^" : "")")
                return event
            }
            defer { monitor.map(NSEvent.removeMonitor) }
            NSApp.postEvent(up, atStart: false)
            if control {
                // The button reads the press from `NSApp.currentEvent`, which only taking it from the queue sets
                NSApp.postEvent(down, atStart: true)
                guard let press = NSApp.nextEvent(matching: .leftMouseDown, until: .distantPast, inMode: .default, dequeue: true)
                else { return "status item: the ctrl-press didn't arrive" }
                window.sendEvent(press)
            } else {
                window.sendEvent(down)
            }
            returned.value = true
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline, state.opened == nil { try? await Task.sleep(for: .milliseconds(50)) }
            // Tasks also run inside a click's tracking loop: only a block for the default mode tells that the
            // click has ended (stuck in it, the watchdog above fails the check)
            await withCheckedContinuation { done in RunLoop.main.perform(inModes: [.default]) { done.resume() } }
            returned.value = true
            guard let opened = state.opened else {
                return "status item: the right-click menu didn't open (events \(seen.events), gallery \(state.galleryOpened))"
            }
            if control, state.galleryOpened || controller.uiCheckPanel != nil { return "status item: the gallery opened, too" }
            return opened.items == 0 ? "status item: the menu has no items" : nil
        }

        nonisolated private final class ClickReturned: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            var value: Bool {
                get { lock.withLock { done } }
                set { lock.withLock { done = newValue } }
            }
        }

        struct OpenedMenu {
            var items = 0
            var stayedOpen = false
            var openFor = Duration.zero
        }

        private final class Tracking {
            var opened: OpenedMenu?
            var galleryOpened = false
            var openedAt = ContinuousClock.now
            var closed = false
        }

        /// How long a menu has to stay open: far longer than a menu that closes by itself (about 50 ms).
        static let hold: TimeInterval = 0.7

        /// Clicks the button's center and closes its menu again once it stayed open for `hold`.
        private static func openMenu(at frame: CGRect, in window: NSWindow) async -> OpenedMenu? {
            guard let view = window.contentView else { return nil }
            let point = view.convert(
                NSPoint(x: frame.midX, y: view.isFlipped ? frame.midY : view.bounds.height - frame.midY), to: nil)
            let state = Tracking()
            let center = NotificationCenter.default
            let begin = center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { note in
                nonisolated(unsafe) let menu = note.object as? NSMenu
                MainActor.assumeIsolated {
                    state.openedAt = .now
                    state.opened = OpenedMenu(items: menu?.items.count ?? 0)
                    // The menu runs its own event loop, in a mode the main queue isn't served in: a timer in that mode
                    let timer = Timer(timeInterval: hold, repeats: false) { _ in
                        MainActor.assumeIsolated {
                            guard !state.closed else { return }
                            state.opened?.stayedOpen = true
                            menu?.cancelTracking()
                        }
                    }
                    RunLoop.main.add(timer, forMode: .common)
                    if let mode = RunLoop.main.currentMode { RunLoop.main.add(timer, forMode: mode) }
                }
            }
            let end = center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    state.closed = true
                    state.opened?.openFor = .now - state.openedAt
                }
            }
            defer {
                center.removeObserver(begin)
                center.removeObserver(end)
            }
            let time = ProcessInfo.processInfo.systemUptime
            let event = { (type: NSEvent.EventType, offset: TimeInterval) in
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: time + offset, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            }
            guard let down = event(.leftMouseDown, 0), let up = event(.leftMouseUp, 0.05) else { return nil }
            // A click: the menu takes the mouse-up from the queue while it tracks
            NSApp.postEvent(up, atStart: false)
            NSApp.sendEvent(down)
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, state.opened == nil || !state.closed {
                try? await Task.sleep(for: .milliseconds(50))
            }
            return state.opened
        }

        nonisolated private static func report(_ message: String) {
            FileHandle.standardError.write(Data("ui-check: \(message)\n".utf8))
        }
    }
#endif
