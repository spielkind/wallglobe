#if DEBUG
    import ScreenCaptureKit
    import SwiftUI

    /// Debug only: `swift run Wallglobe --snapshot <dir> [--source bing|spotlight] [--market en-US]
    /// [--sample <jpeg> [--title <text>] [--caption <text>] [--credit <text>]]…` renders the menu (gallery)
    /// and the settings window to PNG files and quits. With `--sample` the gallery shows the given local
    /// images instead of the feed (no network); each further sample gets a gallery shot of its own (at most
    /// 8 with Bing, 12 with Spotlight, as many as the gallery keeps). Runs on temporary settings and folders
    /// – nothing of the real app is touched, and the desktop isn't changed.
    enum Snapshot {
        struct Request {
            let directory: URL
            let source: Source
            let market: String
            var samples: [Sample] = []
        }

        /// A local image shown as if it came from the feed.
        struct Sample {
            let file: URL
            var title: String
            var caption = ""
            var credit: String?
        }

        /// The snapshot asked for on the command line, parsed before anything else is set up. A
        /// `--snapshot` with missing or invalid arguments prints the usage and exits – it never falls
        /// through to a normal run.
        static let request: Request? = parse(CommandLine.arguments)
        static var isRequested: Bool { request != nil }

        static func parse(_ args: [String]) -> Request? {
            guard args.contains("--snapshot") else { return nil }
            func value(at i: Int) -> String? {
                args.indices.contains(i + 1) && !args[i + 1].hasPrefix("--") && !args[i + 1].isEmpty ? args[i + 1] : nil
            }
            func value(_ name: String) -> String? {
                guard let i = args.firstIndex(of: name) else { return nil }
                return value(at: i) ?? ""
            }
            // Each --title, --caption and --credit belongs to the --sample before it
            var samples: [Sample] = []
            var valid = true
            for (i, arg) in args.enumerated() where ["--sample", "--title", "--caption", "--credit"].contains(arg) {
                guard let text = value(at: i), arg == "--sample" || !samples.isEmpty else {
                    valid = false
                    break
                }
                switch arg {
                case "--sample":
                    let file = URL(filePath: text)
                    // An image ImageIO can decode – checked before any window opens
                    valid =
                        valid
                        && CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) } != nil
                    samples.append(Sample(file: file, title: file.deletingPathExtension().lastPathComponent))
                case "--title": samples[samples.count - 1].title = text
                case "--caption": samples[samples.count - 1].caption = text
                default: samples[samples.count - 1].credit = text
                }
            }
            let market = value("--market") ?? "en-US"
            guard valid, let directory = value("--snapshot"), !directory.isEmpty,
                let source = Source(rawValue: value("--source") ?? "bing"),
                WallpaperClient.markets.contains(market),
                // The gallery keeps only that many images: further shots would repeat
                samples.count <= WallpaperStore.historyLimit(source)
            else {
                FileHandle.standardError.write(
                    Data(
                        """
                        usage: Wallglobe --snapshot <dir> [--source bing|spotlight] [--market \(WallpaperClient.markets.joined(separator: "|"))]
                                         [--sample <jpeg> [--title <text>] [--caption <text>] [--credit <text>]]…
                               (at most \(WallpaperStore.historyLimit(.bing)) samples with Bing, \(WallpaperStore.historyLimit(.spotlight)) with Spotlight)

                        """.utf8))
                exit(64)  // EX_USAGE
            }
            return Request(
                directory: URL(filePath: directory, directoryHint: .isDirectory, relativeTo: .currentDirectory()).absoluteURL,
                source: source, market: market, samples: samples)
        }

        /// Defaults as a new user sees them, on temporary settings and folders, never changing the desktop.
        /// Samples replace the feed: the store gets them from a local stand-in for the network.
        static func makeStore(_ request: Request) -> WallpaperStore {
            let defaults = ["source": request.source.rawValue, "market": request.market]
            guard !request.samples.isEmpty else { return .temporary(name: "snapshot", defaults: defaults) }
            return .temporary(name: "snapshot", defaults: defaults, client: SampleService(request.samples, source: request.source))
        }

        static func runIfRequested(_ store: WallpaperStore) -> Bool {
            guard let request else { return false }
            let dir = request.directory
            Task {
                await store.refreshAndWait(force: true)
                // menu-*.png shows the newest image, menu-2-*.png the next sample and so on
                for shot in 0..<max(request.samples.count, 1) {
                    if shot > 0 { store.select(offset: 1) }
                    // Spotlight has no small previews: load the image (into the temporary folder)
                    if let current = store.current { await store.preview(for: current, download: true) }
                    let name = shot == 0 ? "menu" : "menu-\(shot + 1)"
                    for scheme in [ColorScheme.light, .dark] {
                        let file = "\(name)-\(scheme.suffix).png"
                        // Right before each capture: the shot shows the image it is meant to, with its preview
                        let expected = store.history.indices.contains(shot) ? store.history[shot] : nil
                        guard let expected, store.current?.id == expected.id, store.previews[expected.id] != nil else {
                            fail("\(file): image \(shot + 1) (\(expected?.title ?? "missing")) isn't shown with its preview")
                            store.removeTemporaryData()
                            exit(1)
                        }
                        await capture(menuWindow(store, scheme: scheme), scheme: scheme, to: dir.appending(path: file))
                    }
                }
                // Opened like in the app (first opening: centered, transparent until it has its height)
                for scheme in [ColorScheme.light, .dark] {
                    await capture(SettingsWindow(store: store), scheme: scheme, to: dir.appending(path: "settings-\(scheme.suffix).png")) {
                        ($0 as? SettingsWindow)?.open()
                    }
                }
                store.removeTemporaryData()
                // A capture that failed fails the run
                if failures > 0 { exit(1) }
                NSApp.terminate(nil)
            }
            return true
        }

        /// The gallery as in the popover: its material, blended within the window so the desktop doesn't
        /// shine through, and key and active, so controls show the accent color instead of their inactive look.
        private static func menuWindow(_ store: WallpaperStore, scheme: ColorScheme) -> NSWindow {
            // Drawn as in the active popover, even though a process started from the terminal can't take the focus
            let host = NSHostingView(rootView: MenuView(openSettings: {}).environment(store).environment(\.controlActiveState, .key))
            host.appearance = scheme.appearance
            let size = host.fittingSize
            let background = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
            background.material = .popover
            background.blendingMode = .withinWindow
            background.state = .active
            background.wantsLayer = true
            background.layer?.cornerRadius = 16
            background.layer?.masksToBounds = true
            host.frame = background.bounds
            background.addSubview(host)
            let window = KeyWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.contentView = background
            return window
        }

        /// Shows the window in the middle of the screen – well away from the menu bar, where menu bar
        /// managers would take it for a menu bar item – and captures it with ScreenCaptureKit: offscreen
        /// rendering leaves out Liquid Glass and the accent colors. Needs Screen Recording for the terminal.
        /// `show`: how the window is shown (the settings window shows itself, see `SettingsWindow.open`).
        private static func capture(_ window: NSWindow, scheme: ColorScheme, to url: URL, show: ((NSWindow) -> Void)? = nil) async {
            window.appearance = scheme.appearance
            NSApp.setActivationPolicy(.accessory)
            // The cooperative activate() is ignored for a process started from the terminal
            NSApp.activate(ignoringOtherApps: true)
            if let show {
                show(window)
            } else {
                if let screen = NSScreen.main?.visibleFrame {
                    window.setFrameOrigin(NSPoint(x: screen.midX - window.frame.width / 2, y: screen.midY - window.frame.height / 2))
                }
                window.makeKeyAndOrderFront(nil)
            }
            defer { window.orderOut(nil) }
            try? await Task.sleep(for: .seconds(1.5))  // previews fade in, glass settles
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let captured = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
                    return fail("Window not found for capture: \(url.lastPathComponent)")
                }
                let configuration = SCStreamConfiguration()
                let scale = window.backingScaleFactor
                configuration.width = Int(window.frame.width * scale)
                configuration.height = Int(window.frame.height * scale)
                configuration.showsCursor = false
                configuration.ignoreShadowsSingleWindow = true
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(desktopIndependentWindow: captured), configuration: configuration)
                guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    return fail("Could not encode \(url.lastPathComponent)")
                }
                try png.write(to: url, options: .atomic)
                report("Wrote \(url.path(percentEncoded: false))")
            } catch {
                fail("Capture failed for \(url.path(percentEncoded: false)): \(error.localizedDescription)")
            }
        }

        /// Unbuffered, so nothing is lost if the run ends abruptly.
        private static var failures = 0

        private static func fail(_ message: String) {
            failures += 1
            report(message)
        }

        private static func report(_ message: String) {
            FileHandle.standardError.write(Data("\(message)\n".utf8))
        }

        /// The README shows the default folder and the version being released, not the temporary folder
        /// and "dev" of a debug run.
        static let folderLabel = "~/Pictures/Wallglobe"
        static var version: String? {
            let plist = URL(filePath: FileManager.default.currentDirectoryPath).appending(path: "Resources/Info.plist")
            return (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"]) as? String
        }
    }

    /// Serves the samples as the feed, newest first (one day apart), and their files as images – no network.
    /// The URLs only name the files; they are never fetched.
    nonisolated private struct SampleService: WallpaperService {
        let feed: [Wallpaper]
        let files: [URL: URL]

        init(_ samples: [Snapshot.Sample], source: Source) {
            var feed: [Wallpaper] = [], files: [URL: URL] = [:]
            for (i, sample) in samples.enumerated() {
                let name = Wallpaper.slug(sample.title)
                let url = URL(string: "https://www.bing.com/th?id=OHR.\(name)\(i)_UHD.jpg")!
                let day = Wallpaper.dayFormat.string(from: .now.addingTimeInterval(-Double(i) * 24 * 60 * 60))
                feed.append(
                    Wallpaper(
                        source: source, id: "\(source.rawValue)-sample-\(i)-\(name)", name: name, title: sample.title,
                        caption: sample.caption, credit: sample.credit, infoURL: nil, day: day, uhdURL: url, hdURL: url,
                        thumbnailURL: url))
                files[url] = sample.file
            }
            self.feed = feed
            self.files = files
        }

        func fetch(_ source: Source, market: String, automatic: Bool) async throws -> [Wallpaper] { feed }
        func download(_ wallpaper: Wallpaper, uhd: Bool, automatic: Bool) async throws -> (data: Data, uhd: Bool) {
            (try await getImage(wallpaper.uhdURL, automatic: automatic), uhd)
        }
        func getImage(_ url: URL, automatic: Bool) async throws -> Data {
            guard let file = files[url] else { throw URLError(.fileDoesNotExist) }
            return try Data(contentsOf: file)
        }
    }

    extension ColorScheme {
        fileprivate var suffix: String { self == .dark ? "dark" : "light" }
        fileprivate var appearance: NSAppearance? { NSAppearance(named: self == .dark ? .darkAqua : .aqua) }
    }

    /// Borderless windows can't become key on their own.
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }
#endif
