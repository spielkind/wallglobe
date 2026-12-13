import AppKit

/// The Dock icon: the app's activation policy – regular with the icon, accessory without.
///
/// The icon is switched in the settings window. Without the icon, macOS hands the activation to another
/// app a moment later, and the window would end up behind it: Wallglobe asks to be active again, and the
/// window comes back once it is (`appBecameActive`). Nothing waits for that – if the activation never comes,
/// the window simply stays where it is. The gallery panel and the reopen window are already closed then:
/// they close when the settings window takes the keyboard.
enum DockIcon {
    /// The window the icon was switched in, brought back when the app is active again.
    private static weak var returnTo: NSWindow?

    /// `activate`: switched in Settings – never at launch, which may be in the background (login, Shortcuts).
    static func show(_ shown: Bool, activate: Bool) {
        let policy: NSApplication.ActivationPolicy = shown ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        returnTo = activate ? NSApp.keyWindow : nil
        NSApp.setActivationPolicy(policy)
        // Not the cooperative activate(): another app is about to be the active one, and would decline it
        if activate { NSApp.activate(ignoringOtherApps: true) }
    }

    /// From `applicationDidBecomeActive`: the settings window comes back – unless it was closed meanwhile or
    /// another window has the keyboard.
    static func appBecameActive() {
        guard let window = returnTo else { return }
        returnTo = nil
        guard window.isVisible, NSApp.keyWindow == nil || NSApp.keyWindow === window else { return }
        window.makeKeyAndOrderFront(nil)
    }
}
