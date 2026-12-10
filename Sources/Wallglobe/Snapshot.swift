#if DEBUG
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
                "source": value("--source") ?? "bing", "market": value("--market") ?? "en-US", "autoChange": false,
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
                        render(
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

        private static func render(_ store: WallpaperStore, settings: Bool, to url: URL, scheme: ColorScheme) {
            let view = MenuView(showSettings: settings).environment(store).environment(\.colorScheme, scheme)
                .background(scheme == .dark ? Color(white: 0.16) : Color(white: 0.95))
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let window = NSWindow(
                contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
            print("Wrote \(url.path)")
        }
    }
#endif
