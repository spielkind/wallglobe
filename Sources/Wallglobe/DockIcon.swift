import AppKit

/// The Dock icon: the app's activation policy – regular with the icon, accessory without.
enum DockIcon {
    /// Releases the hold of a switch: once the app is active again, at the latest after 2 seconds.
    private static var pending: (observer: NSObjectProtocol, fallback: Task<Void, Never>, hold: (Bool) -> Void)?
    /// The window that was key when the icon was switched (the settings window): key again afterwards.
    private static weak var window: NSWindow?

    /// `activate`: switched in Settings – never at launch, which may be in the background (login, Shortcuts).
    /// Switching deactivates the app for a moment, which would close the gallery panel or window: `hold` keeps
    /// them until it is active again.
    static func show(_ shown: Bool, activate: Bool, hold: @escaping (Bool) -> Void) {
        let policy: NSApplication.ActivationPolicy = shown ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        guard activate else {
            NSApp.setActivationPolicy(policy)
            return
        }
        if pending == nil {
            hold(true)
            window = NSApp.keyWindow
            // Posted on the main queue
            let observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { release() }
            }
            let fallback = Task {
                try? await Task.sleep(for: .seconds(2))
                release()
            }
            pending = (observer, fallback, hold)
        }
        NSApp.setActivationPolicy(policy)
        NSApp.activate()
    }

    private static func release() {
        guard let pending else { return }
        Self.pending = nil
        NotificationCenter.default.removeObserver(pending.observer)
        pending.fallback.cancel()
        pending.hold(false)
        if let window, window.isVisible {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
        window = nil
    }
}
