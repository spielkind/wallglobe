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
    /// The gallery's panel or window.
    private weak var window: NSWindow?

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
        let picker = NSSharingServicePicker(items: [file])
        picker.delegate = sharing
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    private func end() {
        if let windowClose { NotificationCenter.default.removeObserver(windowClose) }
        windowClose = nil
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

    /// Dismissed without a choice. With a click elsewhere the gallery goes too, as it would without the
    /// picker – closed while still held, so it isn't given the keyboard back first. With the keyboard
    /// (Esc) it stays and gets the keyboard back, wherever the pointer is.
    private func dismissed() {
        let byKeyboard = NSApp.currentEvent.map { $0.type == .keyDown || $0.type == .keyUp } ?? false
        if !byKeyboard, let window, window.isVisible, !window.frame.contains(NSEvent.mouseLocation) { window.close() }
        end()
    }
}
