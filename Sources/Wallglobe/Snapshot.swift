#if DEBUG
    import ScreenCaptureKit
    import SwiftUI

    /// Debug only: `swift run Wallglobe --snapshot <dir> [--source bing|spotlight] [--market en-US]` renders the
    /// menu (gallery + settings) to PNG files and quits. Runs on temporary settings and folders – nothing of
    /// the real app is touched, and the desktop isn't changed.
    enum Snapshot {
        static var isRequested: Bool { CommandLine.arguments.contains("--snapshot") }
        static let suite = "wallglobe-snapshot"
        static let temp = FileManager.default.temporaryDirectory.appending(path: "wallglobe-snapshot-\(UUID().uuidString)")

        static func makeStore() -> WallpaperStore {
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            let args = CommandLine.arguments
            func value(_ name: String) -> String? {
                args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
            }
            defaults.register(defaults: [
                // Defaults as a new user sees them (dryRun keeps the desktop unchanged)
                "source": value("--source") ?? "bing", "market": value("--market") ?? "en-US",
            ])
            return WallpaperStore(
                preferences: Preferences(defaults), library: Library(directory: temp.appending(path: "support")),
                folder: temp.appending(path: "Pictures"))
        }

        static func runIfRequested(_ store: WallpaperStore) -> Bool {
            let args = CommandLine.arguments
            guard let i = args.firstIndex(of: "--snapshot"), args.indices.contains(i + 1) else { return false }
            let dir = URL(filePath: args[i + 1], directoryHint: .isDirectory)
            Task {
                store.dryRun = true
                await store.refreshAndWait(force: true)
                // Spotlight has no small previews: load the image (into the temporary folder)
                if let current = store.current { await store.preview(for: current, download: true) }
                for (name, settings) in [("menu", false), ("settings", true)] {
                    for scheme in [ColorScheme.light, .dark] {
                        await render(
                            store, settings: settings, to: dir.appending(path: "\(name)-\(scheme == .dark ? "dark" : "light").png"),
                            scheme: scheme)
                    }
                }
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: URL.libraryDirectory.appending(path: "Preferences/\(suite).plist"))
                try? FileManager.default.removeItem(at: temp)
                NSApp.terminate(nil)
            }
            return true
        }

        /// Shows the view in a real window and captures it with ScreenCaptureKit: offscreen rendering
        /// leaves out Liquid Glass and the accent colors. Needs Screen Recording for the terminal.
        private static func render(_ store: WallpaperStore, settings: Bool, to url: URL, scheme: ColorScheme) async {
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            // Drawn as in the active popover, even though a process started from the terminal can't take the focus
            let host = NSHostingView(
                rootView: MenuView(showSettings: settings).environment(store).environment(\.controlActiveState, .key))
            host.appearance = appearance
            let size = host.fittingSize
            // Like the popover: its material, blended within the window so the desktop doesn't shine through
            let background = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
            background.material = .popover
            background.blendingMode = .withinWindow
            background.state = .active
            background.wantsLayer = true
            background.layer?.cornerRadius = 16
            background.layer?.masksToBounds = true
            host.frame = background.bounds
            background.addSubview(host)
            // Key and active, so controls show the accent color instead of their inactive look
            let window = KeyWindow(
                contentRect: NSRect(x: 80, y: 80, width: size.width, height: size.height), styleMask: .borderless, backing: .buffered,
                defer: false)
            window.appearance = appearance
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.contentView = background
            NSApp.setActivationPolicy(.accessory)
            // The cooperative activate() is ignored for a process started from the terminal
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil) }
            try? await Task.sleep(for: .seconds(1.5))  // previews fade in, glass settles
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let captured = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
                    return print("Window not found for capture")
                }
                let configuration = SCStreamConfiguration()
                let scale = window.backingScaleFactor
                configuration.width = Int(size.width * scale)
                configuration.height = Int(size.height * scale)
                configuration.showsCursor = false
                configuration.ignoreShadowsSingleWindow = true
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(desktopIndependentWindow: captured), configuration: configuration)
                try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
                print("Wrote \(url.path)")
            } catch {
                print("Capture failed: \(error.localizedDescription)")
            }
        }

        /// The README shows the default folder and the version being released, not the temporary folder
        /// and "dev" of a debug run.
        static let folderLabel = "~/Pictures/Wallglobe"
        static var version: String? {
            let plist = URL(filePath: FileManager.default.currentDirectoryPath).appending(path: "Resources/Info.plist")
            return (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"]) as? String
        }
    }

    /// Borderless windows can't become key on their own.
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }
#endif
