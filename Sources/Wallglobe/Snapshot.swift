#if DEBUG
    import SwiftUI

    /// Debug only: `swift run Wallglobe --snapshot <dir>` renders the menu (gallery + settings) to PNG files and quits.
    enum Snapshot {
        static func runIfRequested(_ store: WallpaperStore) -> Bool {
            let args = CommandLine.arguments
            guard let i = args.firstIndex(of: "--snapshot"), args.indices.contains(i + 1) else { return false }
            let dir = URL(filePath: args[i + 1], directoryHint: .isDirectory)
            Task {
                store.dryRun = true
                await store.refreshAndWait(force: true)
                if let current = store.current { await store.preview(for: current) }
                for (name, settings) in [("menu", false), ("settings", true)] {
                    for scheme in [ColorScheme.light, .dark] {
                        render(
                            store, settings: settings, to: dir.appending(path: "\(name)-\(scheme == .dark ? "dark" : "light").png"),
                            scheme: scheme)
                    }
                }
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
