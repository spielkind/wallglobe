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
    /// A Spotlight image that came again: the day it did. `day` stays, because it is in the name of its file.
    var returnedDay: String? = nil

    /// Spotlight only serves one (4K) size.
    var hasSizes: Bool { uhdURL != hdURL }

    func isPublished(at time: Date) -> Bool { source != .bing || (published ?? .distantPast) <= time }

    /// `2026-12-09_bing_TempleApollo-1a2b3c4d_uhd.jpg`. The hash of the full id keeps images apart that
    /// share a name (other market, same title); the size keeps an HD fallback from standing in for UHD.
    func fileName(uhd: Bool, upgrade: Bool = false) -> String {
        let stem = upgrade && uhd && hasSizes ? name + "4K" : name
        return "\(day)_\(source.rawValue)_\(stem)-\(Self.shortHash(id))_\(uhd || !hasSizes ? "uhd" : "hd").jpg"
    }

    /// Older versions could have stored an HD response in the UHD slot. Keep that file (possibly
    /// the desktop picture) and give a real upgrade its own name with the same image ID hash.
    var fileNames: [String] {
        hasSizes ? [fileName(uhd: true, upgrade: true), fileName(uhd: true), fileName(uhd: false)] : [fileName(uhd: true)]
    }

    /// Including the dimmed light/dark variants.
    var allFileNames: [String] { fileNames + fileNames.map(Desktop.dimmedName) }

    /// The day for display, e.g. "9 Dec" (a calendar day, so it is formatted in UTC).
    var displayDay: String {
        guard let date = Self.dayFormat.date(from: returnedDay ?? day) else { return day }
        var style = Date.FormatStyle.dateTime.day().month(.abbreviated)
        style.timeZone = .gmt
        return date.formatted(style)
    }

    /// Everything a feed or a stored history file provides is checked before use: the day and name end
    /// up in file names, the URLs are fetched or opened.
    var isValid: Bool {
        Self.isValidDay(day) && returnedDay.map(Self.isValidDay) != false && !name.isEmpty && name == Self.slug(name) && !id.isEmpty
            && id.utf8.count <= Self.maxIDBytes
            && [title, caption, credit ?? ""].allSatisfy { $0.count <= Self.maxTextLength && $0.utf8.count <= Self.maxTextBytes }
            && WallpaperClient.isAllowed(uhdURL) && WallpaperClient.isAllowed(hdURL)
            && (thumbnailURL.map(WallpaperClient.isAllowed) ?? true)
            && (infoURL.map { WallpaperClient.webLink($0.absoluteString) != nil } ?? true)
    }

    static let maxIDBytes = 300
    static let maxTextLength = 500
    /// Also in bytes: one character can carry any number of combining marks (megabytes of them).
    static let maxTextBytes = 2000

    /// `yyyy-MM-dd`, a real calendar day between 2000 and 2199. Plain byte checks: this runs for every
    /// entry of the archive (thousands) when it is read.
    static func isValidDay(_ day: String) -> Bool {
        let b = Array(day.utf8)
        guard b.count == 10, b[4] == UInt8(ascii: "-"), b[7] == UInt8(ascii: "-") else { return false }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for i in range {
                guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b[i]) else { return nil }
                value = value * 10 + Int(b[i] - UInt8(ascii: "0"))
            }
            return value
        }
        guard let year = number(0..<4), let month = number(5..<7), let dayOfMonth = number(8..<10),
            (2000...2199).contains(year), (1...12).contains(month)
        else { return false }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        return (1...days).contains(dayOfMonth)
    }

    /// Feed text for display: one line, without control characters and bidirectional overrides (which
    /// could disguise text or a file extension), of sane length. Joiners (emoji, Indic scripts) stay.
    static func cleanText(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace
                && (scalar.properties.generalCategory == .lineSeparator
                    || scalar.properties.generalCategory == .paragraphSeparator || scalar == "\n" || scalar == "\r" || scalar == "\t")
            {
                scalars.append(" ")
            } else if scalar.properties.generalCategory == .control || [0x200E, 0x200F, 0x061C].contains(scalar.value)
                || [0x202A...0x202E, 0x2066...0x2069].contains(where: { $0.contains(scalar.value) })
            {
                continue
            } else {
                scalars.append(scalar)
            }
        }
        // Whole scalars up to the byte limit (a character piled up with marks loses the rest of them)
        var limited = String.UnicodeScalarView()
        var bytes = 0
        for scalar in String(scalars).trimmingCharacters(in: .whitespaces).unicodeScalars {
            bytes += UTF8.width(scalar)
            guard bytes <= maxTextBytes else { break }
            limited.append(scalar)
        }
        return String(String(limited).prefix(maxTextLength))
    }

    /// The same image with another day (Spotlight repeats keep the day they were first seen).
    func withDay(_ day: String) -> Wallpaper {
        Wallpaper(
            source: source, id: id, name: name, title: title, caption: caption, credit: credit, infoURL: infoURL, day: day,
            published: published, uhdURL: uhdURL, hdURL: hdURL, thumbnailURL: thumbnailURL)
    }

    static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = .gmt
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// What two images have in common if they are the same photo. Only Bing's names tell: a Spotlight image without a
    /// title shares its name with others.
    /// The day isn't part of it: some regions have a photo days earlier or later than others.
    var photo: String { source == .bing ? "\(source.rawValue) \(name)" : id }

    func isSamePhoto(as other: Wallpaper) -> Bool {
        id == other.id || (source == .bing && other.source == .bing && name == other.name)
    }

    /// Bing's ids name the region: `bing-OHR.TempleApollo_DE-DE5931597426`.
    func isFrom(market: String) -> Bool { id.contains("_\(market.uppercased())") }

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
