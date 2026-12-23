import Foundation
import ImageIO

/// File probes use snapshots. The store reserves the files and rechecks its state after each wait.
nonisolated enum ImageFileChecks {
    @concurrent
    static func isReadableFile(_ url: URL) async -> Bool { FileManager.default.isReadableFile(atPath: url.path) }

    @concurrent
    static func reapplyChecks(wanted: Set<URL>, shown: Set<URL>, folders: [URL], ownFolders: [URL]) async -> (
        managed: Set<URL>, shown: [URL: ShownPicture]
    ) {
        (
            wanted.filter { isManaged($0, folders: folders) },
            Dictionary(uniqueKeysWithValues: shown.map { ($0, Desktop.kind(of: $0, ownFolders: ownFolders)) })
        )
    }

    static func isManaged(_ url: URL, folders: [URL]) -> Bool {
        let parent = url.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
        let folders = folders.map { $0.standardizedFileURL.path(percentEncoded: false) }
        return folders.contains { $0 == parent || $0 == parent + "/" || $0 + "/" == parent } && Desktop.isOwnFile(url)
    }

    @concurrent
    static func firstCachedImage(_ candidates: [URL], owned: [String: String]) async -> URL? {
        let states = await fileStates(candidates, owned: owned)
        return zip(candidates, states).first { $0.1 == .usable }?.0
    }

    @concurrent
    static func cachedSize(_ candidates: [URL], owned: [String: String]) async -> ImageDimensions? {
        let states = await fileStates(candidates, owned: owned)
        var best: ImageDimensions?
        for (file, state) in zip(candidates, states) where state == .usable {
            guard let size = ImageDimensions(CGImageSourceCreateWithURL(file as CFURL, nil)) else { continue }
            if size.isUHD { return size }
            if size.width > (best?.width ?? 0) { best = size }
        }
        return best
    }

    @concurrent
    static func isSmallerCopy(_ file: URL, identity: String) async -> Bool {
        guard let ids = Desktop.identities(file), identity == ids.current || identity == ids.legacy,
            let size = ImageDimensions(CGImageSourceCreateWithURL(file as CFURL, nil))
        else { return false }
        return !size.isUHD
    }

    /// What is at an image's name: nothing, a usable image (`Desktop.isCachedImage`), or something that
    /// blocks it (see `reportBlocked`).
    /// `stale`: the folder changed while it was looked at – the result is about the old one.
    enum FileState: Sendable { case missing, usable, blocked, stale }

    /// The file checks off the main actor: on a network drive that stopped responding they can hang.
    @concurrent
    static func fileStates(_ urls: [URL], owned: [String: String]) async -> [FileState] {
        await FileTestSeams.beforeCachedImageCheck?()
        FileTestSeams.duringCachedImageCheck?()
        let states = urls.map { url -> FileState in
            if Desktop.isMissing(url) { return .missing }
            return Desktop.isCachedImage(url, recorded: owned[Desktop.canonicalPath(url)]) ? .usable : .blocked
        }
        await FileTestSeams.afterCachedImageCheck?()
        return states
    }

    @concurrent
    static func missingFiles(_ candidates: [String: [URL]], owned: [String: String]) async -> Set<String> {
        Set(candidates.filter { !$0.value.contains { Desktop.isCachedImage($0, recorded: owned[Desktop.canonicalPath($0)]) } }.keys)
    }

    struct OwnedFilesScan: Sendable {
        /// Path → identity of the regular files there now.
        var identities: [String: String] = [:]
        var sizes: [String: Int64] = [:]
        /// Recorded entries (path → identity) whose file is gone or another one, in a folder that can be read.
        var gone: [String: String] = [:]
        /// Entries recorded by an earlier version (see `Desktop.isLegacyIdentity`) whose file is still there,
        /// on the volume of the app's own data: path → their identity now. Elsewhere they stay as they are –
        /// the device number may belong to another drive by now – and never allow deleting the file.
        var upgrades: [String: (legacy: String, identity: String)] = [:]
        /// What the stored lists protect; `nil` if not asked for or not readable.
        var protection: Library.Protection?
        /// Entries under another spelling of their path (recorded by earlier versions, see
        /// `Desktop.canonicalPath`) whose file both spellings name: path → its key.
        var rekeys: [String: String] = [:]
    }

    /// `dataIn`: the app's data folder, whose volume (the startup disk's) can't be replaced while it runs.
    @concurrent
    static func scan(owned: [String: String], historiesIn directory: URL?, dataIn data: URL, preview: Bool = false) async -> OwnedFilesScan
    {
        var scan = OwnedFilesScan()
        var readable: [String: Bool] = [:]
        var volumes: [URL: String] = [:]
        let dataVolume = Desktop.volumeUUID(of: data)
        for (path, recorded) in owned {
            if Task.isCancelled { return OwnedFilesScan() }
            let url = URL(filePath: path)
            // Both identities from one descriptor: they describe the same file
            if let ids = Desktop.identities(url) {
                // A volume whose UUID can't be read: unknown – neither ours nor another file
                guard Desktop.allowsDeletion(ids.current) else { continue }
                // A different drive may temporarily occupy the same mount point.
                if let slash = recorded.firstIndex(of: "/"), !ids.current.hasPrefix(recorded[...slash]) { continue }
                let key = Desktop.canonicalPath(url)
                if key != path, Desktop.isSameFile(path, key) { scan.rekeys[path] = key }
                scan.identities[url.path(percentEncoded: false)] = ids.current
                if preview, ids.current == recorded, Desktop.isOwnFileName(url.lastPathComponent) {
                    scan.sizes[path] = ids.bytes
                }
                if Desktop.isLegacyIdentity(recorded) {
                    if ids.legacy != recorded {
                        scan.gone[path] = recorded
                    } else if let dataVolume, ids.current.hasPrefix(dataVolume + "/") {
                        scan.upgrades[path] = (recorded, ids.current)
                    }
                } else if Desktop.allowsDeletion(recorded), ids.current != recorded {
                    scan.gone[path] = recorded
                }
                continue
            }
            // A folder or link in its place, or gone – the latter only if the folder can be read and says so,
            // not on an unmounted volume, without access or on an I/O error. A regular file that can't be
            // opened (no access, I/O error) is unknown, not gone.
            let parent = url.deletingLastPathComponent()
            if !Desktop.isLegacyIdentity(recorded) {
                let volume = volumes[parent] ?? Desktop.volumeUUID(of: parent) ?? Desktop.unknownVolume
                volumes[parent] = volume
                guard volume != Desktop.unknownVolume, recorded.hasPrefix(volume + "/") else { continue }
            }
            var info = stat()
            guard lstat(url.path(percentEncoded: false), &info) != 0 else {
                if (info.st_mode & S_IFMT) != S_IFREG { scan.gone[path] = recorded }
                continue
            }
            guard errno == ENOENT else { continue }
            let folder = parent.path(percentEncoded: false)
            let isReadable = readable[folder] ?? Desktop.isReadableFolder(folder)
            readable[folder] = isReadable
            if isReadable { scan.gone[path] = recorded }
        }
        scan.protection = directory.flatMap { Library.protection(in: $0, preview: preview) }
        return scan
    }
}
