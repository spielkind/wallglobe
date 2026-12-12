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
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
                report("FAIL the check didn't finish within 60 s")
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
                // CI only: a menu bar item on a developer's Mac would stay in menu bar managers like Bartender
                if ProcessInfo.processInfo.environment["CI"] != nil {
                    if let message = await checkPopoverWindows(store) {
                        fail(message)
                    } else {
                        report("ok popover: no window of its own inside the menu bar")
                    }
                    if let message = await checkStatusItemMenu(store) {
                        fail(message)
                    } else {
                        report("ok status item menu: opens, app stays responsive")
                    }
                }
                store.removeTemporaryData()
                exit(failures == 0 ? 0 : 1)
            }
        }

        /// Right-clicks the menu bar item: its menu has to open, and once it's closed the click has to be over –
        /// a menu shown while the button still tracked the press left the app waiting for the release for good.
        private static func checkStatusItemMenu(_ store: WallpaperStore) async -> String? {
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
                    with: type, location: point, modifierFlags: [], timestamp: time + offset, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .rightMouseDown ? 1 : 0)
            }
            guard let down = event(.rightMouseDown, 0), let up = event(.rightMouseUp, 0.05) else { return "status item: no events" }
            NSApp.postEvent(up, atStart: false)
            window.sendEvent(down)
            returned.value = true
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline, state.opened == nil { try? await Task.sleep(for: .milliseconds(50)) }
            guard let opened = state.opened else { return "status item: the right-click menu didn't open" }
            return opened.items == 0 ? "status item: the menu has no items" : nil
        }

        /// Opens and closes the popover while watching the app's windows: none may lie within the menu bar –
        /// menu bar managers like Bartender take such a window (the popover's zoom animation started and ended
        /// as one) for another menu bar item and keep it.
        private static func checkPopoverWindows(_ store: WallpaperStore) async -> String? {
            let controller = StatusItemController(store: store) {}
            defer { controller.remove() }
            try? await Task.sleep(for: .seconds(1))
            guard let button = controller.uiCheckButton, let window = button.window else { return "popover: no button" }
            // The menu bar's height on the screen with the button (taller with a notch)
            let screen = window.screen ?? NSScreen.main
            let menuBarHeight = screen.map { $0.frame.maxY - $0.visibleFrame.maxY } ?? NSStatusBar.system.thickness
            let watcher = WindowWatcher(
                pid: ProcessInfo.processInfo.processIdentifier, menuBarHeight: max(menuBarHeight, NSStatusBar.system.thickness))
            watcher.start()
            let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            let time = ProcessInfo.processInfo.systemUptime
            for (type, offset) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseUp, 0.05)] {
                if let event = NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: time + offset, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
                {
                    if type == .leftMouseUp { NSApp.postEvent(event, atStart: false) } else { window.sendEvent(event) }
                }
            }
            try? await Task.sleep(for: .seconds(1.5))
            let opened = controller.isPopoverShown
            controller.closePopover()
            try? await Task.sleep(for: .seconds(1.5))
            let inside = watcher.stop()
            report("popover: menu bar \(Int(menuBarHeight)) pt, \(watcher.samples) window samples")
            guard opened else { return "popover: it didn't open" }
            return inside.isEmpty ? nil : "popover: windows inside the menu bar: \(inside.prefix(3).joined(separator: ", "))"
        }

        /// Polls the window list off the main thread, so it also sees the frames of an animation.
        nonisolated private final class WindowWatcher: @unchecked Sendable {
            private let lock = NSLock()
            private var running = true
            private var found: [String] = []
            private var sampled = 0
            var samples: Int { lock.withLock { sampled } }
            private let pid: Int32
            private let menuBarHeight: CGFloat

            init(pid: Int32, menuBarHeight: CGFloat) {
                self.pid = pid
                self.menuBarHeight = menuBarHeight
            }

            func start() {
                Thread.detachNewThread { [self] in
                    while lock.withLock({ running }) {
                        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
                        // The menu bar item's own window (if it has one in this process) is meant to be there
                        lock.withLock { sampled += list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid }.count }
                        for info in list
                        where (info[kCGWindowOwnerPID as String] as? Int32) == pid
                            && (info[kCGWindowLayer as String] as? Int) != Int(CGWindowLevelForKey(.statusWindow))
                        {
                            guard let bounds = info[kCGWindowBounds as String] as? [String: CGFloat], let y = bounds["Y"],
                                let height = bounds["Height"], let width = bounds["Width"], width > 0, height > 0,
                                y + height <= menuBarHeight
                            else { continue }
                            let found = "\(Int(width))×\(Int(height)) at y \(Int(y))"
                            lock.withLock { self.found.append(found) }
                        }
                        usleep(2_000)
                    }
                }
            }

            func stop() -> [String] {
                lock.withLock {
                    running = false
                    return found
                }
            }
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
