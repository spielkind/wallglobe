import AppKit
import SwiftUI

/// The menu's window under the menu bar icon: a panel of its own, like the menus of other menu bar apps,
/// rather than an NSPopover shown from the icon. A popover shown from the icon takes part in the menu
/// bar's presentation of it, and menu bar managers like Bartender (on macOS 26) record that as a second
/// Wallglobe item for good.
///
/// It takes the keyboard without making Wallglobe the active app, sizes itself to the gallery, and
/// closes when it loses the keyboard (a click elsewhere, another app, another menu) or with Esc.
final class MenuPanel: NSPanel {
    /// Gap between the menu bar and the panel.
    static let gap: CGFloat = 5
    static let cornerRadius: CGFloat = 16

    private let controller: NSHostingController<AnyView>
    weak var galleryStore: WallpaperStore?
    private var sizeObservation: NSKeyValueObservation?
    /// The menu bar icon's frame on screen the panel hangs from.
    private var anchor: NSRect = .zero
    private weak var anchorScreen: NSScreen?

    init(content: some View) {
        controller = NSHostingController(rootView: AnyView(content))
        controller.sizingOptions = .preferredContentSize
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .utilityWindow
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]

        // The material of a popover, with its rounded corners
        let background = NSVisualEffectView()
        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = Self.cornerRadius
        background.layer?.masksToBounds = true
        let host = controller.view
        host.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            host.topAnchor.constraint(equalTo: background.topAnchor),
            host.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        contentView = background
        // The gallery grows and shrinks (image loaded, caption shown): the panel follows, its top edge stays
        sizeObservation = controller.observe(\.preferredContentSize, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.place() }
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow, galleryStore?.handleSaveShortcut(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    /// Esc closes it, as it did the popover.
    override func cancelOperation(_ sender: Any?) {
        close()
    }

    /// Shows the panel under `icon` (the menu bar icon's frame on screen) and gives it the keyboard.
    func show(under icon: NSRect, on screen: NSScreen?) {
        anchor = icon
        anchorScreen = screen
        place()
        makeKeyAndOrderFront(nil)
    }

    /// Centered under the icon, on the icon's display and within it, below the menu bar – also when the bar
    /// is hidden (full screen, auto-hide) and the icon sits above the screen.
    private func place() {
        let size = controller.preferredContentSize
        guard size.width > 0, size.height > 0,
            let screen = anchorScreen ?? NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: $0.frame.midY)) })
                ?? NSScreen.main
        else { return }
        let menuBar = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY)
        let top = min(anchor.minY, screen.frame.maxY - menuBar) - Self.gap
        let margin: CGFloat = 8
        let x = min(max(anchor.midX - size.width / 2, screen.frame.minX + margin), screen.frame.maxX - margin - size.width)
        let frame = NSRect(x: x.rounded(), y: (top - size.height).rounded(), width: size.width, height: size.height)
        if frame != self.frame { setFrame(frame, display: isVisible) }
    }
}

extension WallpaperStore {
    /// A SwiftUI Menu only registers its items' key equivalents while it is open.
    func handleSaveShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags == .command, event.charactersIgnoringModifiers?.lowercased() == "s", current != nil, holdingUI == 0 else {
            return false
        }
        if !event.isARepeat { Task { await saveCopy() } }
        return true
    }
}
