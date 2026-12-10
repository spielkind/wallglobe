import Foundation

enum Source: String, Codable, CaseIterable, Identifiable, Sendable {
    case bing, spotlight
    var id: String { rawValue }
    var label: String { self == .bing ? "Bing" : "Windows Spotlight" }
}

/// A wallpaper from any source, normalized for display and caching.
nonisolated struct Wallpaper: Codable, Identifiable, Hashable, Sendable {
    let source: Source
    let id: String
    /// Short, filesystem-safe name, e.g. `TempleApollo`.
    let name: String
    let title: String
    let caption: String
    let credit: String?
    let infoURL: URL?
    /// Calendar day the image belongs to (`yyyy-MM-dd`), independent of the Mac's time zone.
    let day: String
    let uhdURL: URL
    let hdURL: URL
    let thumbnailURL: URL?

    /// Spotlight only serves one (4K) size.
    var hasSizes: Bool { uhdURL != hdURL }

    /// `2026-12-09_bing_TempleApollo_uhd.jpg` – the size is part of the name, so an HD
    /// fallback never stands in for a later UHD download.
    func fileName(uhd: Bool) -> String {
        "\(day)_\(source.rawValue)_\(name)_\(uhd || !hasSizes ? "uhd" : "hd").jpg"
    }

    var fileNames: [String] { hasSizes ? [fileName(uhd: true), fileName(uhd: false)] : [fileName(uhd: true)] }

    /// The day for display, e.g. "9 Dec" (a calendar day, so it is formatted in UTC).
    var displayDay: String {
        guard let date = Self.dayFormat.date(from: day) else { return day }
        var style = Date.FormatStyle.dateTime.day().month(.abbreviated)
        style.timeZone = .gmt
        return date.formatted(style)
    }

    static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .gmt
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func slug(_ text: String) -> String {
        let s = String(text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII })
        return s.isEmpty ? "image" : String(s.prefix(60))
    }
}

nonisolated extension Wallpaper {
    /// Splits Bing's "Description (© Author)" into its parts.
    static func splitCopyright(_ text: String) -> (caption: String, credit: String?) {
        guard text.hasSuffix(")"), let open = text.range(of: " (©", options: .backwards) else {
            return (text, nil)
        }
        let credit = text[text.index(open.lowerBound, offsetBy: 2)..<text.index(before: text.endIndex)]
        return (String(text[..<open.lowerBound]), String(credit))
    }
}
