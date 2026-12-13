import AppKit

/// The save and open panels the store asks for a location with. Not modal: the app keeps working
/// (downloads, Shortcuts) while a panel is open, and only one is up at a time – a second request brings the
/// open panel forward instead of stacking another one.
///
/// `hold` tells the caller while the panel is up: it takes the focus from the gallery panel or window,
/// which stay open meanwhile.
enum FilePanels {
    private static var active: NSSavePanel?

    /// Where to save a copy of an image; `nil` when cancelled.
    static func saveLocation(suggestedName: String, hold: (Bool) -> Void) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.allowedContentTypes = [.jpeg]
        return await present(panel, hold: hold)
    }

    /// A folder for the images, starting in `directory`; `nil` when cancelled.
    static func folder(startingAt directory: URL, hold: (Bool) -> Void) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = directory
        panel.prompt = String(localized: "Choose")
        return await present(panel, hold: hold)
    }

    /// Wallglobe isn't the active app when this comes from the gallery panel or the menu bar icon's menu, and
    /// the cooperative `activate()` is declined then: the panel would open behind the active app's windows.
    private static func present(_ panel: NSSavePanel, hold: (Bool) -> Void) async -> URL? {
        if let active {
            NSApp.activate(ignoringOtherApps: true)
            active.makeKeyAndOrderFront(nil)
            return nil
        }
        active = panel
        // Before the panel takes the focus
        hold(true)
        defer {
            hold(false)
            active = nil
        }
        NSApp.activate(ignoringOtherApps: true)
        let response = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }
        return response == .OK ? panel.url : nil
    }
}
