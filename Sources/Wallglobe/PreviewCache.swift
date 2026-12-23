import AppKit
import Observation

/// Only the gallery's decoded thumbnails and their UI state. Full-size files belong to `ImageRepository`.
@Observable
final class PreviewCache {
    private(set) var images: [String: NSImage] = [:]
    private(set) var failed: Set<String> = []
    private var awaitingDownload: Set<String> = []
    private var loading: [String: UUID] = [:]

    func needsDownload(_ id: String) -> Bool { awaitingDownload.contains(id) }
    func isLoading(_ id: String) -> Bool { loading[id] != nil }

    /// Browsing back to a Spotlight image must not offer a second download while the first is running.
    func waitForConsent(_ id: String) {
        if !isLoading(id) { awaitingDownload.insert(id) }
    }

    /// Track the worker, not the gallery waiter: closing the panel may leave other callers attached.
    func trackDownload<File: Sendable>(of wallpaper: Wallpaper, using fetch: () async -> File?) async -> File? {
        guard !Task.isCancelled else { return nil }
        guard wallpaper.thumbnailURL == nil else { return await fetch() }
        let id = wallpaper.id, token = UUID()
        awaitingDownload.remove(id)
        loading[id] = token
        defer { if loading[id] == token { loading[id] = nil } }
        return await fetch()
    }

    /// Read the selection again after decoding: the user may have browsed on or closed the gallery.
    func decode(_ id: String, file: URL?, data: Data?, width: Int, keeping neighbourhood: () -> Set<String>) async {
        guard !Task.isCancelled, neighbourhood().contains(id) else { return }
        failed.remove(id)
        let image = await Desktop.thumbnail(of: file, data: data, width: width)
        let keep = neighbourhood()
        guard !Task.isCancelled, keep.contains(id) else { return }
        guard let image else {
            failed.insert(id)
            return
        }
        awaitingDownload.remove(id)
        images = images.filter { keep.contains($0.key) }
        images[id] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    /// The current image and its neighbours, or an archive pick and the image to return to.
    static func neighbourhood(in gallery: [Wallpaper], selection: GalleryState) -> Set<String> {
        let index = selection.index
        guard gallery.indices.contains(index) else { return Set([selection.outside?.id].compactMap { $0 }) }
        if let outside = selection.outside { return [outside.id, gallery[index].id] }
        return Set(gallery[max(0, index - 1)...min(gallery.count - 1, index + 1)].map(\.id))
    }

    func prune(history: [Wallpaper], favorites: [Wallpaper]) {
        let ids = Set(history.map(\.id) + favorites.map(\.id))
        images = images.filter { ids.contains($0.key) }
        failed.formIntersection(ids)
        awaitingDownload.formIntersection(ids)
    }

    func release(keeping id: String?) {
        images = images.filter { $0.key == id }
    }
}
