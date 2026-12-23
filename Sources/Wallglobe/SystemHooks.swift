import AppKit
import Network

/// What the store observes and schedules with: the system's, or stand-ins in tests.
struct SystemHooks {
    /// Sleep and wake, screens, sessions, mounts, Spaces (`NSWorkspace`'s center).
    var workspaceNotifications: NotificationCenter
    /// Display changes (`NSApplication`'s, posted to the default center).
    var appNotifications: NotificationCenter
    /// Network changes: whether there is one, and whether background downloads may use it.
    var network: () -> any AsyncSequence<(satisfied: Bool, usable: Bool), Never>
    var makeScheduler: (_ identifier: String) -> NSBackgroundActivityScheduler
    var open: @MainActor (URL) -> Void
    var reveal: @MainActor (URL) -> Void
    /// The Dock icon: shown or not, `activate` when switched in Settings.
    var dockIcon: @MainActor (_ shown: Bool, _ activate: Bool) -> Void = DockIcon.show
    var loginItem: LoginItem = .main
    /// Where to save a copy, and which folder to use: `nil` when cancelled. `hold` is told while the panel is up.
    var saveLocation: @MainActor (_ suggestedName: String, _ hold: (Bool) -> Void) async -> URL? = FilePanels.saveLocation
    var folderLocation: @MainActor (_ start: URL, _ hold: (Bool) -> Void) async -> URL? = FilePanels.folder

    /// The access to the chosen folder.
    var folderScope = SecurityScope()

    static var live: SystemHooks {
        SystemHooks(
            workspaceNotifications: NSWorkspace.shared.notificationCenter, appNotifications: .default,
            network: {
                NWPathMonitor().map { path in
                    let satisfied = path.status == .satisfied
                    return (satisfied, satisfied && !path.isConstrained && !path.isExpensive)
                }
            },
            makeScheduler: NSBackgroundActivityScheduler.init(identifier:),
            open: { NSWorkspace.shared.open($0) }, reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) })
    }
}
