import Foundation

/// The app's mountain-and-sun mark and the existing system symbols.
struct MenuBarSymbol: Identifiable {
    let name: String
    let label: LocalizedStringResource
    var id: String { name }

    static let custom = "wallglobe"
    static let all = [
        MenuBarSymbol(name: "photo", label: "Photo"),
        MenuBarSymbol(name: custom, label: "Wallglobe"),
        MenuBarSymbol(name: "photo.on.rectangle.angled", label: "Photos"),
        MenuBarSymbol(name: "photo.stack", label: "Stack"),
        MenuBarSymbol(name: "photo.artframe", label: "Frame"),
        MenuBarSymbol(name: "mountain.2", label: "Mountains"),
        MenuBarSymbol(name: "display", label: "Display"),
    ]
}
