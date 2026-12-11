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
        guard let (partial, _) = try await makeAppearancePartial(from: source, for: target) else { return false }
        try await Desktop.publish(partial, to: target)
        return true
    }

    /// The light/dark HEIC as a temporary file next to `target` and its identity, for `Desktop.publish`
    /// (see `Desktop.writePartial`); `nil` if something is at `target` already.
    @concurrent
    static func makeAppearancePartial(from source: URL, for target: URL) async throws -> (partial: URL, identity: String)? {
        if !Desktop.isMissing(target) { return nil }
        guard let input = CGImageSourceCreateWithURL(source as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0, width * height <= WallpaperClient.maxImageArea,
            // Decoded with its orientation applied and no larger than an 8K screen needs
            let light = CGImageSourceCreateThumbnailAtIndex(
                input, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 7680,
                    kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
                ] as CFDictionary),
            let dark = darkened(light)
        else { throw CocoaError(.fileReadCorruptFile) }

        let partial = Desktop.partialURL(for: target)
        do {
            guard let output = CGImageDestinationCreateWithURL(partial as CFURL, UTType.heic.identifier as CFString, 2, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let options = [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary
            CGImageDestinationAddImageAndMetadata(output, light, try appearanceMetadata(), options)
            CGImageDestinationAddImage(output, dark, options)
            guard CGImageDestinationFinalize(output), let identity = Desktop.syncedIdentity(partial) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return (partial, identity)
        } catch {
            Desktop.unlinkFile(partial)
            throw error
        }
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
                // RGB even for CMYK or grayscale sources, which can't be drawn into a context of their own space
                space: image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: rect)
        context.setFillColor(CGColor(gray: 0, alpha: amount))
        context.fill(rect)
        return context.makeImage()
    }
}
