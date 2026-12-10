import Foundation

enum Source: String, Codable, CaseIterable, Identifiable, Sendable {
    case bing, spotlight
    var id: String { rawValue }
    var label: String { self == .bing ? "Bing" : "Windows Spotlight" }
}

/// A wallpaper from any source, normalized for display and caching.
nonisolated struct Wallpaper: Codable, Identifiable, Hashable, Sendable {
    let source: Source
    /// Unique per image and market, e.g. `bing-OHR.TempleApollo_DE-DE5931597426`.
    let id: String
    /// Short, filesystem-safe name, e.g. `TempleApollo`.
    let name: String
    let title: String
    let caption: String
    let credit: String?
    let infoURL: URL?
    /// Calendar day the image belongs to (`yyyy-MM-dd`), independent of the Mac's time zone.
    let day: String
    /// When the feed published the image (Bing only) – used to plan the next check.
    var published: Date? = nil
    let uhdURL: URL
    let hdURL: URL
    let thumbnailURL: URL?

    /// Spotlight only serves one (4K) size.
    var hasSizes: Bool { uhdURL != hdURL }

    /// `2026-12-09_bing_TempleApollo-1a2b3c4d_uhd.jpg`. The hash of the full id keeps images apart that
    /// share a name (other market, same title); the size keeps an HD fallback from standing in for UHD.
    func fileName(uhd: Bool) -> String {
        "\(day)_\(source.rawValue)_\(name)-\(Self.shortHash(id))_\(uhd || !hasSizes ? "uhd" : "hd").jpg"
    }

    var fileNames: [String] { hasSizes ? [fileName(uhd: true), fileName(uhd: false)] : [fileName(uhd: true)] }

    /// Including the dimmed light/dark variants.
    var allFileNames: [String] { fileNames + fileNames.map(Desktop.dimmedName) }

    /// The day for display, e.g. "9 Dec" (a calendar day, so it is formatted in UTC).
    var displayDay: String {
        guard let date = Self.dayFormat.date(from: day) else { return day }
        var style = Date.FormatStyle.dateTime.day().month(.abbreviated)
        style.timeZone = .gmt
        return date.formatted(style)
    }

    /// Everything a feed or a stored history file provides is checked before use: the day and name end
    /// up in file names, the URLs are fetched or opened.
    var isValid: Bool {
        Self.isValidDay(day) && !name.isEmpty && name == Self.slug(name) && !id.isEmpty
            && WallpaperClient.isAllowed(uhdURL) && WallpaperClient.isAllowed(hdURL)
            && (thumbnailURL.map(WallpaperClient.isAllowed) ?? true)
            && (infoURL.map { WallpaperClient.webLink($0.absoluteString) != nil } ?? true)
    }

    static func isValidDay(_ day: String) -> Bool {
        guard day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil, let year = Int(day.prefix(4)) else { return false }
        return (2000...2199).contains(year) && dayFormat.date(from: day) != nil
    }

    static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = .gmt
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func slug(_ text: String) -> String {
        let s = String(text.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) })
        return s.isEmpty ? "image" : String(s.prefix(60))
    }

    /// Stable 8-hex-digit FNV-1a hash (Swift's `hashValue` changes between launches).
    static func shortHash(_ text: String) -> String {
        var hash: UInt32 = 0x811C_9DC5
        for byte in text.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 0x0100_0193
        }
        return String(format: "%08x", hash)
    }
}

nonisolated extension Wallpaper {
    /// Splits Bing's "Description (© Author)" into its parts at the first " (©".
    static func splitCopyright(_ text: String) -> (caption: String, credit: String?) {
        guard text.hasSuffix(")"), let open = text.range(of: " (©") else { return (text, nil) }
        let credit = text[text.index(open.lowerBound, offsetBy: 2)..<text.index(before: text.endIndex)]
        return (String(text[..<open.lowerBound]), String(credit))
    }
}
