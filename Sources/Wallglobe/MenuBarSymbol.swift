import Foundation

/// SF Symbols offered for the menu bar, in the style of the system's own menu bar items.
struct MenuBarSymbol: Identifiable {
    let name: String
    let label: LocalizedStringResource
    var id: String { name }

    static let all = [
        MenuBarSymbol(name: "photo", label: "Photo"),
        MenuBarSymbol(name: "photo.on.rectangle.angled", label: "Photos"),
        MenuBarSymbol(name: "photo.stack", label: "Stack"),
        MenuBarSymbol(name: "photo.artframe", label: "Frame"),
        MenuBarSymbol(name: "mountain.2", label: "Mountains"),
        MenuBarSymbol(name: "display", label: "Display"),
    ]
}
