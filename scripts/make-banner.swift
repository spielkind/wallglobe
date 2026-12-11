// Renders the README banner – a slim strip of a public-domain NASA photo with the app icon, name and
// tagline – as docs/images/banner-light.jpg and banner-dark.jpg. Draws into bitmaps only: no windows.
//
//   swift scripts/make-banner.swift <photo.jpg>
//
// The README uses NASA's "Eye of the Sahara" (ISS, public domain):
// https://www.nasa.gov/image-detail/iss075e0274930/
import AppKit

let args = CommandLine.arguments
guard args.count == 2, let photo = NSImage(contentsOfFile: args[1]) else {
    FileHandle.standardError.write(Data("usage: swift scripts/make-banner.swift <photo.jpg>\n".utf8))
    exit(64)
}
let images = URL(filePath: "docs/images", directoryHint: .isDirectory)
guard let icon = NSImage(contentsOf: images.appending(path: "icon.png")) else { fatalError("docs/images/icon.png missing") }

// Pixels: the README's full width (about 830 pt) at 2×, a slim strip
let size = CGSize(width: 1660, height: 360)

func render(dark: Bool) throws {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    defer { NSGraphicsContext.restoreGraphicsState() }
    let bounds = CGRect(origin: .zero, size: size)

    // The photo filling the strip (aspect fill), its center band
    let scale = max(size.width / photo.size.width, size.height / photo.size.height)
    let fill = CGSize(width: photo.size.width * scale, height: photo.size.height * scale)
    photo.draw(in: CGRect(x: (size.width - fill.width) / 2, y: (size.height - fill.height) / 2, width: fill.width, height: fill.height))

    // Darker on the left for the text; darker overall for Dark Mode
    NSGradient(colors: [
        NSColor.black.withAlphaComponent(dark ? 0.75 : 0.55), NSColor.black.withAlphaComponent(dark ? 0.45 : 0.05),
    ])!.draw(in: bounds, angle: 0)

    // Icon, name and tagline, vertically centered
    let iconSize: CGFloat = 200
    icon.draw(in: CGRect(x: 70, y: (size.height - iconSize) / 2, width: iconSize, height: iconSize))
    let text = CGFloat(70 + iconSize + 30)
    NSAttributedString(
        string: "Wallglobe", attributes: [.font: NSFont.systemFont(ofSize: 96, weight: .bold), .foregroundColor: NSColor.white]
    )
    .draw(at: CGPoint(x: text, y: 170))
    NSAttributedString(
        string: "The image of the day on your Mac's desktop",
        attributes: [
            .font: NSFont.systemFont(ofSize: 40, weight: .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.88),
        ]
    )
    .draw(at: CGPoint(x: text + 4, y: 110))

    let url = images.appending(path: dark ? "banner-dark.jpg" : "banner-light.jpg")
    try rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82])!.write(to: url, options: .atomic)
    print("✓ \(url.relativePath)")
}

try render(dark: false)
try render(dark: true)
