import Foundation

/// What a screen shows, as far as it matters for replacing it.
nonisolated enum ShownPicture: CaseIterable {
    /// One of Wallglobe's images in its folder.
    case own
    /// The macOS default, or a picture that definitely no longer exists: nobody's choice.
    case vacant
    /// Chosen by the user or another app – also Apple's pictures and those the sandbox can't see.
    case foreign
    /// It can't be read and may be anything.
    case unknown
}

/// What Wallglobe wants the displays to show.
struct DesktopIntent: Equatable {
    /// The file for displays without an entry of their own.
    var fallback: String?
    /// Display key → file.
    var displays: [String: String]

    var files: Set<String> { Set(displays.values).union([fallback].compactMap { $0 }) }

    func file(for screen: DesktopScreen) -> URL? { (displays[screen.key] ?? fallback).map { URL(filePath: $0) } }

    /// An image was chosen for all displays, or one for each. `files` are those that really show theirs, and
    /// `screens` all connected displays, the main one first. `keepingOthers`: with an image per display, one
    /// that is unplugged right now or failed keeps its own.
    mutating func showEverywhere(_ files: [String: String], on screens: [String], keepingOthers: Bool) {
        if let main = screens.first.flatMap({ files[$0] }) { fallback = main }
        let kept = keepingOthers ? displays.filter { files[$0.key] == nil } : [:]
        // The fallback alone is enough only after one image was set everywhere, with nothing kept for later
        let uniform = kept.isEmpty && files.count == screens.count && Set(files.values).count <= 1
        displays = uniform ? [:] : kept.merging(files) { $1 }
    }

    /// Some displays got images of their own; the others keep theirs. The fallback stays, unless there is none
    /// yet or the main display's image moved to another folder (`movingFallback`).
    mutating func show(_ files: [String: String], on screens: [String], movingFallback: Bool = false) {
        if fallback == nil {
            fallback = screens.lazy.compactMap { files[$0] }.first
        } else if movingFallback, let main = screens.first.flatMap({ files[$0] }) {
            fallback = main
        }
        displays.merge(files) { $1 }
    }

    func replacing(_ replacement: (String) -> String?) -> DesktopIntent {
        DesktopIntent(fallback: fallback.map { replacement($0) ?? $0 }, displays: displays.mapValues { replacement($0) ?? $0 })
    }
}

/// The only place that changes the desktop, and the rules for what may be replaced.
struct DesktopReconciler {
    /// Why the desktop is compared with the intent.
    enum Trigger: CaseIterable {
        /// Another Space became visible, or a display was connected.
        case newlyVisible
        /// Dimming was switched: Wallglobe's images are swapped for their variant.
        case dimming

        func mayReplace(_ shown: ShownPicture) -> Bool {
            switch (self, shown) {
            case (.newlyVisible, .own), (.newlyVisible, .vacant), (.dimming, .own), (.dimming, .vacant): true
            case (.newlyVisible, .foreign), (.newlyVisible, .unknown), (.dimming, .foreign), (.dimming, .unknown): false
            }
        }
    }

    let desktop: any DesktopEnvironment

    /// The picture on each screen (by display key).
    var shown: [String: URL] {
        Dictionary(
            desktop.screens.compactMap { screen in desktop.imageURL(for: screen).map { (screen.key, $0) } },
            uniquingKeysWith: { first, _ in first })
    }

    /// Puts the intended images on Spaces and displays that just became visible. `wanted` is asked once
    /// more right before the desktop changes: the checks take time, and a newer state wins.
    func showOnNewlyVisible(_ intent: DesktopIntent, from images: ImageRepository, wanted: () -> Bool) async {
        let screens = desktop.screens
        let shown = shown
        let checks = await images.reapplyChecks(wanted: Set(screens.compactMap(intent.file)), shown: Set(shown.values))
        guard wanted() else { return }
        set(where: shown) { screen in
            guard let current = shown[screen.key], Trigger.newlyVisible.mayReplace(checks.shown[current] ?? .unknown) else { return nil }
            // Only Wallglobe's own images in its folders – the stored paths could have been edited
            return intent.file(for: screen).flatMap { checks.managed.contains($0) ? $0 : nil }
        }
    }

    /// Swaps Wallglobe's images for their (un)dimmed variant, on the desktop and in the intent. `wanted` is asked
    /// once the variants are ready. `record` gets the new intent and the files put on the desktop, before the
    /// desktop changes. Returns the first error of a screen.
    func swapVariants(
        of intent: () -> DesktopIntent, from images: ImageRepository, dimmed: @MainActor () -> Bool, wanted: () async -> Bool,
        record: (DesktopIntent, [String]) -> Void
    ) async -> Error? {
        var shown: [URL: ImageLease] = [:]
        var intended: [String: ImageLease] = [:]
        repeat {
            (shown, intended) = ([:], [:])
            let ownFolders = images.ownFolders
            // What the screens show now – the Space may have changed since the menu was opened
            for case let url? in Desktop.shownWallpapers(on: desktop)
            where Trigger.dimming.mayReplace(Desktop.kind(of: url, ownFolders: ownFolders)) {
                shown[url] = await images.counterpart(of: url, dimmed: dimmed)
            }
            for path in intent().files { intended[path] = await images.counterpart(of: URL(filePath: path), dimmed: dimmed) }
            guard await wanted() else { return nil }
            // Another folder is in use by now: looked at again there
        } while !shown.values.allSatisfy(images.isCurrent) || !intended.values.allSatisfy(images.isCurrent)
        // Swapped in what is intended now: an image set meanwhile (on one display, say) already has the right
        // variant and stays as it is recorded
        record(intent().replacing { intended[$0]?.url.path }, shown.values.map(\.url.path))
        return set { screen in desktop.imageURL(for: screen).flatMap { shown[$0.standardizedFileURL]?.url } }.error
    }

    /// Sets images only on screens that still show the picture they had `before`: one set meanwhile stays.
    @discardableResult
    func set(where before: [String: URL], _ files: (DesktopScreen) -> URL?) -> (succeeded: Set<String>, error: Error?) {
        set { screen in
            guard let current = desktop.imageURL(for: screen), current == before[screen.key] else { return nil }
            return files(screen)
        }
    }

    /// Sets an image per screen (`nil`: leave the screen alone). Keeps going if one screen fails, and tells
    /// which screens (display keys) show their image afterwards and the first error.
    @discardableResult
    func set(_ files: (DesktopScreen) -> URL?) -> (succeeded: Set<String>, error: Error?) {
        var firstError: Error?
        var succeeded: Set<String> = []
        for screen in desktop.screens {
            guard let file = files(screen) else { continue }
            do {
                if desktop.imageURL(for: screen) != file { try desktop.setImageURL(file, for: screen) }
                succeeded.insert(screen.key)
            } catch {
                firstError = firstError ?? error
            }
        }
        return (succeeded, firstError)
    }
}
