import AppKit

/// The share picker for an image, shown from a view in the gallery. The picker – and services like Messages
/// – show a popover of their own that takes the focus from the gallery: it is held open until the picker is
/// dismissed or the chosen service is done, at the latest until the gallery closes (Esc, the icon).
@MainActor final class SharePicker: NSObject, NSSharingServicePickerDelegate, NSSharingServiceDelegate {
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

    nonisolated func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        // Dismissed without a choice; a chosen service ends it when it is done
        let dismissed = service == nil
        MainActor.assumeIsolated {
            guard dismissed else { return }
            // With a click elsewhere the gallery goes too, as it would without the picker – closed while
            // still held, so it isn't given the keyboard back first
            if let window, window.isVisible, !window.frame.contains(NSEvent.mouseLocation) { window.close() }
            end()
        }
    }

    nonisolated func sharingServicePicker(
        _ picker: NSSharingServicePicker, delegateFor sharingService: NSSharingService
    ) -> (any NSSharingServiceDelegate)? {
        MainActor.assumeIsolated { self }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        MainActor.assumeIsolated { end() }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        MainActor.assumeIsolated { end() }
    }
}
