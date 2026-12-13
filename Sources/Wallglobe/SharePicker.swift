import AppKit

/// The share picker for an image, shown from a view in the gallery. Services like Messages show a popover of
/// their own that takes the focus from the gallery: it is held open until the picker is dismissed or the chosen
/// service is done, at the latest until the gallery closes (Esc, the icon).
///
/// Only from the gallery, not from the menu bar icon: a picker shown from the icon sits in the menu bar, and
/// menu bar managers like Bartender record it as another Wallglobe item for good.
@MainActor final class SharePicker: NSObject, NSSharingServicePickerDelegate, nonisolated NSSharingServiceDelegate {
    /// The picker that is up, kept alive while it or its service is busy.
    private static var current: SharePicker?

    private let hold: (Bool) -> Void
    private var holding = false
    private var windowClose: NSObjectProtocol?
    /// Clicks in other apps while the picker is up: a dismissal by such a click closes the gallery, too.
    private var outsideClicks: Any?
    private var clickedElsewhere = false
    /// The gallery's panel or window.
    private weak var window: NSWindow?
    /// Another app activated while the picker is up (⌘-Tab, the Dock): the user went there, as with a click.
    private var appActivated: Any?

    private init(hold: @escaping (Bool) -> Void) {
        self.hold = hold
    }

    static func show(_ file: URL, from view: NSView, hold: @escaping (Bool) -> Void) {
        current?.end()
        let sharing = SharePicker(hold: hold)
        current = sharing
        sharing.holding = true
        sharing.window = view.window
        hold(true)
        // Posted on the main queue
        sharing.windowClose = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: view.window, queue: .main
        ) { [weak sharing] _ in
            MainActor.assumeIsolated { sharing?.end() }
        }
        // Posted on the main queue
        sharing.appActivated = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak sharing] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let other = app.map { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier } ?? false
            MainActor.assumeIsolated { if other { sharing?.clickedElsewhere = true } }
        }
        sharing.outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak sharing] _ in
            // The monitor's thread isn't documented: to the main actor
            Task { @MainActor in sharing?.clickedElsewhere = true }
        }
        let picker = NSSharingServicePicker(items: [file])
        picker.delegate = sharing
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    private func end() {
        if let windowClose { NotificationCenter.default.removeObserver(windowClose) }
        windowClose = nil
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        if let appActivated { NSWorkspace.shared.notificationCenter.removeObserver(appActivated) }
        appActivated = nil
        if holding {
            holding = false
            hold(false)
        }
        if Self.current === self { Self.current = nil }
    }

    // The picker's delegate methods carry no actor in the SDK and their thread isn't documented: the
    // dismissal goes to the main actor instead of assuming it is already there
    nonisolated func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        // A chosen service ends it when it is done
        guard service == nil else { return }
        Task { @MainActor in dismissed() }
    }

    nonisolated func sharingServicePicker(
        _ picker: NSSharingServicePicker, delegateFor sharingService: NSSharingService
    ) -> (any NSSharingServiceDelegate)? { self }

    // The service's delegate methods are main-actor methods in the SDK (NS_SWIFT_UI_ACTOR)
    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) { serviceEnded() }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) { serviceEnded() }

    /// Shared, or the service was cancelled (also with a click into another app): like a menu after a
    /// choice, the gallery goes – closed while still held, so it never gets the keyboard back behind
    /// another app.
    private func serviceEnded() {
        if let window, window.isVisible { window.close() }
        end()
    }

    /// Dismissed without a choice. With a click in another app (or a switch to one) the gallery goes too, as it would without the
    /// picker – closed while still held, so it isn't given the keyboard back first. Otherwise (Esc, VoiceOver,
    /// a click in the gallery) it stays and gets the keyboard back. The click's report may come in after
    /// this, so a button still down outside the gallery counts, too.
    private func dismissed() {
        guard let window, window.isVisible else { return end() }
        if Self.closesGallery(
            clickedElsewhere: clickedElsewhere, buttonsDown: NSEvent.pressedMouseButtons != 0,
            at: NSEvent.mouseLocation, gallery: window.frame)
        {
            window.close()
        }
        end()
    }

    /// A dismissal by a click in another app: reported by the monitor, or – its report may come in later – a
    /// button still down outside the gallery.
    nonisolated static func closesGallery(clickedElsewhere: Bool, buttonsDown: Bool, at mouse: NSPoint, gallery: NSRect) -> Bool {
        clickedElsewhere || (buttonsDown && !gallery.contains(mouse))
    }
}
