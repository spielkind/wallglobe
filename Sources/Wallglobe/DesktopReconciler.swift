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

    func file(for screen: DesktopScreen) -> URL? { (displays[screen.key] ?? fallback).map { URL(filePath: $0) } }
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

    /// Puts the intended images on Spaces and displays that just became visible. `wanted` is asked once
    /// more right before the desktop changes: the checks take time, and a newer state wins.
    func showOnNewlyVisible(_ intent: DesktopIntent, from images: ImageRepository, wanted: () -> Bool) async {
        let screens = desktop.screens
        let shown = Dictionary(
            screens.compactMap { screen in desktop.imageURL(for: screen).map { (screen.key, $0) } }, uniquingKeysWith: { first, _ in first }
        )
        let checks = await images.reapplyChecks(wanted: Set(screens.compactMap(intent.file)), shown: Set(shown.values))
        guard wanted() else { return }
        set { screen in
            // Only on a screen that still shows the picture checked here for it
            guard let current = desktop.imageURL(for: screen), current == shown[screen.key],
                Trigger.newlyVisible.mayReplace(checks.shown[current] ?? .unknown)
            else { return nil }
            // Only Wallglobe's own images in its folders – the stored paths could have been edited
            return intent.file(for: screen).flatMap { checks.managed.contains($0) ? $0 : nil }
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
