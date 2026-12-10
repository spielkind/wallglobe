import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Dimming in Dark Mode without the app doing anything at runtime: a HEIC file with the original and a
/// darker copy, tagged so that macOS itself shows the right one for the current appearance (the format of
/// Apple's own light/dark wallpapers).
nonisolated enum Dimming {
    static let amount: CGFloat = 0.35

    /// Writes the light/dark HEIC next to the JPEG (`…_dim.heic`) unless something is there already.
    /// Returns whether it created the file (only then is it Wallglobe's).
    @discardableResult
    @concurrent
    static func makeAppearanceImage(from source: URL, to target: URL) async throws -> Bool {
        if !Desktop.isMissing(target) { return false }
        guard let input = CGImageSourceCreateWithURL(source as CFURL, nil),
            let light = CGImageSourceCreateImageAtIndex(input, 0, nil),
            let dark = darkened(light)
        else { throw CocoaError(.fileReadCorruptFile) }

        let partial = target.deletingLastPathComponent().appending(path: ".\(target.lastPathComponent).\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: partial) }
        guard let output = CGImageDestinationCreateWithURL(partial as CFURL, UTType.heic.identifier as CFString, 2, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let options = [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary
        CGImageDestinationAddImageAndMetadata(output, light, try appearanceMetadata(), options)
        CGImageDestinationAddImage(output, dark, options)
        guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
        try Desktop.moveIntoPlace(partial, target)
        return true
    }

    /// XMP `apple_desktop:apr`: a property list naming the light (`l`) and dark (`d`) image index.
    static func appearanceMetadata() throws -> CGImageMetadata {
        let metadata = CGImageMetadataCreateMutable()
        guard
            CGImageMetadataRegisterNamespaceForPrefix(
                metadata, "http://ns.apple.com/namespace/1.0/" as CFString, "apple_desktop" as CFString, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        let plist = try PropertyListSerialization.data(fromPropertyList: ["l": 0, "d": 1], format: .binary, options: 0)
        guard CGImageMetadataSetValueWithPath(metadata, nil, "apple_desktop:apr" as CFString, plist.base64EncodedString() as CFString)
        else { throw CocoaError(.fileWriteUnknown) }
        return metadata
    }

    static func darkened(_ image: CGImage) -> CGImage? {
        guard
            let context = CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: rect)
        context.setFillColor(CGColor(gray: 0, alpha: amount))
        context.fill(rect)
        return context.makeImage()
    }
}
