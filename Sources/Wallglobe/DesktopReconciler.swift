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

    /// Whether Wallglobe's image may be put back over it on a Space or display that became visible.
    var mayBeReplaced: Bool { self == .own || self == .vacant }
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
    /// yet.
    mutating func show(_ files: [String: String], on screens: [String]) {
        if fallback == nil { fallback = screens.lazy.compactMap { files[$0] }.first }
        displays.merge(files) { $1 }
    }

    func replacing(_ replacement: (String) -> String?) -> DesktopIntent {
        DesktopIntent(fallback: fallback.map { replacement($0) ?? $0 }, displays: displays.mapValues { replacement($0) ?? $0 })
    }
}

/// The only place that changes the desktop, and the rules for what may be replaced.
struct DesktopReconciler {
    let desktop: any DesktopEnvironment

    /// The picture on each screen (by display key).
    var shown: [String: URL] {
        Dictionary(
            desktop.screens.compactMap { screen in desktop.imageURL(for: screen).map { (screen.key, $0) } },
            uniquingKeysWith: { first, _ in first })
    }

    /// Puts the intended images on Spaces and displays that just became visible. `wanted` is asked once
    /// more right before the desktop changes: the checks take time, and a newer state wins.
    /// Returns whether it still was.
    @discardableResult
    func showOnNewlyVisible(_ intent: DesktopIntent, from images: ImageRepository, wanted: () -> Bool) async -> Bool {
        let screens = desktop.screens
        let shown = shown
        let checks = await images.reapplyChecks(wanted: Set(screens.compactMap(intent.file)), shown: Set(shown.values))
        guard wanted() else { return false }
        set(where: shown) { screen in
            guard let current = shown[screen.key], (checks.shown[current] ?? .unknown).mayBeReplaced else { return nil }
            // Only Wallglobe's own images in its folders – the stored paths could have been edited
            return intent.file(for: screen).flatMap { checks.managed.contains($0) ? $0 : nil }
        }
        return true
    }

    /// Swaps files (canonical path → new file) on the desktop and in the intent: for their variant, or for the
    /// copy in another folder. Everything else stays as it is. Returns the first error of a screen.
    func replace(_ files: [String: URL], in intent: inout DesktopIntent) -> Error? {
        intent = intent.replacing { files[Desktop.canonicalPath(URL(filePath: $0))]?.path }
        return set { screen in desktop.imageURL(for: screen).flatMap { files[Desktop.canonicalPath($0)] } }.error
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
