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
    private let releaseKeepingKeyboard: () -> Void
    private var holding = false
    private var windowClose: NSObjectProtocol?
    /// Esc and clicks in the gallery while the picker is up: a dismissal by one of them keeps the gallery.
    private var ownEvents: Any?
    private var dismissedHere = false
    /// The gallery's panel or window.
    private weak var window: NSWindow?
    /// The app in front when the picker opened (the gallery panel doesn't activate Wallglobe).
    private var frontmost: pid_t?

    private init(hold: @escaping (Bool) -> Void, releaseKeepingKeyboard: @escaping () -> Void) {
        self.hold = hold
        self.releaseKeepingKeyboard = releaseKeepingKeyboard
    }

    /// `releaseKeepingKeyboard`: ends the hold without giving the gallery the keyboard back.
    static func show(
        _ file: URL, from view: NSView, hold: @escaping (Bool) -> Void, releaseKeepingKeyboard: @escaping () -> Void
    ) {
        current?.end()
        let sharing = SharePicker(hold: hold, releaseKeepingKeyboard: releaseKeepingKeyboard)
        current = sharing
        sharing.holding = true
        sharing.window = view.window
        sharing.frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        hold(true)
        // Posted on the main queue
        sharing.windowClose = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: view.window, queue: .main
        ) { [weak sharing] _ in
            MainActor.assumeIsolated { sharing?.end() }
        }
        // Local events, handled on the main thread: Esc in the picker, a click in the gallery
        sharing.ownEvents = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) {
            [weak sharing] event in
            MainActor.assumeIsolated {
                guard let sharing else { return }
                let gallery = event.window != nil && event.window === sharing.window
                if (event.type == .keyDown && event.keyCode == 53) || (event.type != .keyDown && gallery) {
                    sharing.dismissedHere = true
                }
            }
            return event
        }
        let picker = NSSharingServicePicker(items: [file])
        picker.delegate = sharing
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    private func end(returningKeyboard: Bool = true) {
        if let windowClose { NotificationCenter.default.removeObserver(windowClose) }
        windowClose = nil
        if let ownEvents { NSEvent.removeMonitor(ownEvents) }
        ownEvents = nil
        if holding {
            holding = false
            if returningKeyboard { hold(false) } else { releaseKeepingKeyboard() }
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

    /// Dismissed without a choice. Only with Esc or a click in the gallery the gallery stays and gets the
    /// keyboard back. Anything else took the user elsewhere (a click in another app, ⌘-Tab, Spotlight or
    /// another app's panel, which may not even activate its app): the gallery goes too, as it would without
    /// the picker – closed while still held, so it isn't given the keyboard back first. VoiceOver dismisses the
    /// picker without such an event: while no other app came to the front the gallery stays then, but doesn't
    /// take the keyboard (it may be in Spotlight or another panel) – VoiceOver moves back to it.
    private func dismissed() {
        guard let window, window.isVisible else { return end() }
        if dismissedHere { return end() }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let stillHere = front == frontmost || front == ProcessInfo.processInfo.processIdentifier
        guard NSWorkspace.shared.isVoiceOverEnabled, stillHere else {
            window.close()
            return end()
        }
        end(returningKeyboard: false)
    }

}
