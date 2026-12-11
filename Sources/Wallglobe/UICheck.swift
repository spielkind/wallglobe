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
    /// temporary settings and folders, creates no menu bar item and quits with 1 if a check failed.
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
                store.removeTemporaryData()
                exit(failures == 0 ? 0 : 1)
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
