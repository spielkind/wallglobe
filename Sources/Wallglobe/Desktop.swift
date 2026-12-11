import AppKit
import os

nonisolated let log = Logger(subsystem: "io.github.spielkind.wallglobe", category: "app")

/// Where downloaded images live and how they're put on the desktop.
enum Desktop {
    /// The real home folder (inside the sandbox `NSHomeDirectory()` points into the app's container).
    nonisolated static let realHome: URL = {
        let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(filePath: home, directoryHint: .isDirectory)
    }()

    /// `~/Pictures/Wallglobe`
    nonisolated static var defaultFolder: URL { realHome.appending(path: "Pictures/Wallglobe", directoryHint: .isDirectory) }

    /// `~/…` for display.
    nonisolated static func displayPath(_ url: URL) -> String {
        func trimmed(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
        let path = trimmed(url.path(percentEncoded: false))
        let home = trimmed(realHome.path(percentEncoded: false))
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// A stable key per display (its UUID survives reconnecting and rearranging). Identical monitors
    /// without serial numbers can share a UUID; those get their position appended.
    static func key(of screen: NSScreen) -> String {
        let screens = NSScreen.screens
        let base = uuid(of: screen)
        let before = screens.prefix { $0 !== screen }.filter { uuid(of: $0) == base }.count
        return before == 0 ? base : "\(base)#\(before + 1)"
    }

    private static func uuid(of screen: NSScreen) -> String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number(of: screen))?.takeRetainedValue() else { return screen.localizedName }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// The display's number while it is connected (`kCGNullDirectDisplay` if unknown).
    static func number(of screen: NSScreen) -> CGDirectDisplayID {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? kCGNullDirectDisplay
    }

    /// Sets an image per screen (`nil`: leave the screen alone). Keeps going if one screen fails and
    /// reports the first error.
    static func apply(
        _ files: (DesktopScreen) -> URL?, on desktop: any DesktopEnvironment, onlyReplacing replaceable: ((URL?) -> Bool)? = nil
    ) throws {
        if let error = applyEach(files, on: desktop, onlyReplacing: replaceable).error { throw error }
    }

    /// Like `apply`, but reports which screens (display keys) show their image afterwards, so that a
    /// failure on one screen doesn't hide the success on the others.
    @discardableResult
    static func applyEach(
        _ files: (DesktopScreen) -> URL?, on desktop: any DesktopEnvironment, onlyReplacing replaceable: ((URL?) -> Bool)? = nil
    ) -> (succeeded: Set<String>, error: Error?) {
        var firstError: Error?
        var succeeded: Set<String> = []
        for screen in desktop.screens {
            guard let file = files(screen) else { continue }
            let current = desktop.imageURL(for: screen)
            if current == file {
                succeeded.insert(screen.key)
                continue
            }
            guard replaceable?(current) ?? true else { continue }
            do {
                try desktop.setImageURL(file, for: screen)
                succeeded.insert(screen.key)
            } catch {
                firstError = firstError ?? error
            }
        }
        return (succeeded, firstError)
    }

    /// What the screens show right now (`nil` where it can't be read).
    static func shownWallpapers(on desktop: any DesktopEnvironment) -> [URL?] {
        desktop.screens.map { desktop.imageURL(for: $0)?.standardizedFileURL }
    }

    /// What macOS shows on a new Space or display that nobody has configured: the default desktop
    /// (`/System/Library/CoreServices/DefaultDesktop.heic`, a link into `/System/Library/Wallpapers/.default`).
    nonisolated static func isDefaultWallpaper(_ url: URL?) -> Bool {
        guard let path = url?.standardizedFileURL.path(percentEncoded: false) else { return true }
        return path == "/System/Library/CoreServices/DefaultDesktop.heic"
            || path.hasPrefix("/System/Library/Wallpapers/.default/")
    }

    /// Wallpapers Wallglobe may replace when re-applying on other Spaces and displays: the macOS default,
    /// pictures that definitely no longer exist and Wallglobe's own images in its folder(s). Everything
    /// else – including Apple pictures and pictures the sandbox can't see – was chosen by the user.
    /// A screen whose wallpaper can't be read (`nil`) is left alone: it may show anything.
    nonisolated static func isReplaceable(_ url: URL?, ownFolders: [URL]) -> Bool {
        guard let url else { return false }
        if isDefaultWallpaper(url) || isMissing(url) { return true }
        let folder = url.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
        let inOwnFolder = ownFolders.contains { $0.standardizedFileURL.path(percentEncoded: false) == folder }
        return inOwnFolder && isOwnFileName(url.lastPathComponent, includingLegacy: true)
    }

    /// Only "no such file" counts – inside the sandbox, files the app may not read also look absent.
    nonisolated static func isMissing(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) != 0 && errno == ENOENT
    }

    /// A folder that can be opened and listed right now (not on an unmounted volume or out of the sandbox's reach).
    nonisolated static func isReadableFolder(_ path: String) -> Bool {
        guard let folder = opendir(path) else { return false }
        closedir(folder)
        return true
    }

    /// Our files are named `yyyy-MM-dd_<source>_<name>-<hash>_<uhd|hd>.jpg` (ASCII only), dimmed variants
    /// `…_<uhd|hd>_dim.heic`. Older versions used names without hash or size; those are recognised for
    /// re-applying, never for deleting.
    nonisolated static func isOwnFileName(_ name: String, includingLegacy: Bool = false) -> Bool {
        if includingLegacy,
            name.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}_(bing|spotlight)_[A-Za-z0-9]+(-[0-9a-f]{8})?(_(uhd|hd))?\.jpg/) != nil
        {
            return true
        }
        return name.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}_(bing|spotlight)_[A-Za-z0-9]+-[0-9a-f]{8}_(uhd|hd)(\.jpg|_dim\.heic)/)
            != nil
    }

    /// `…_uhd.jpg` ⇄ `…_uhd_dim.heic`
    nonisolated static func dimmedName(_ name: String) -> String {
        name.hasSuffix(".jpg") ? String(name.dropLast(4)) + "_dim.heic" : name
    }

    nonisolated static func undimmedName(_ name: String) -> String {
        name.hasSuffix("_dim.heic") ? String(name.dropLast(9)) + ".jpg" : name
    }

    /// A regular file (not a folder or symlink) with our naming scheme.
    nonisolated static func isOwnFile(_ url: URL) -> Bool {
        guard isOwnFileName(url.lastPathComponent),
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    /// Identifies the regular file at a path, so a file the user put at the same path later is not mistaken
    /// for ours: `<volume UUID>/<file number>/<creation time>`. Device numbers are handed out again on every
    /// mount and file numbers are only unique per volume (a fresh drive numbers its files like any other,
    /// FAT reuses them at once), so the volume's UUID and the file's creation time are part of it.
    nonisolated static func fileIdentity(_ url: URL) -> String? {
        let folder = open(url.deletingLastPathComponent().path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return nil }
        defer { close(folder) }
        return identity(of: url.lastPathComponent, in: folder)
    }

    /// `fileIdentity` of `name` in an open folder (links are not followed).
    nonisolated static func identity(of name: String, in folder: Int32) -> String? {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let birth = info.st_birthtimespec
        return "\(volumeUUID(folder) ?? "-")/\(info.st_ino)/\(birth.tv_sec).\(birth.tv_nsec)"
    }

    /// Identities recorded by versions before 0.4.0 (`<device>:<file number>`). They never allow deleting a
    /// file – the device number may belong to another drive by now – see `isLegacyMatch`.
    nonisolated static func isLegacyIdentity(_ identity: String) -> Bool { !identity.contains("/") }

    /// Whether the file at `url` is the one a legacy identity was recorded for, as far as it can tell.
    nonisolated static func isLegacyMatch(_ url: URL, _ identity: String) -> Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
            && "\(info.st_dev):\(info.st_ino)" == identity
    }

    /// The UUID of the volume an open file or folder is on (`nil` if it has none, e.g. some network shares).
    nonisolated static func volumeUUID(_ descriptor: Int32) -> String? {
        var info = statfs()
        guard fstatfs(descriptor, &info) == 0 else { return nil }
        let mount = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_UUID)
        var buffer = [UInt8](repeating: 0, count: 64)
        guard getattrlist(mount, &request, &buffer, buffer.count, 0) == 0 else { return nil }
        // A 4-byte length, then the UUID
        let uuid = buffer.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: 4, as: uuid_t.self)) }
        return uuid.uuidString == "00000000-0000-0000-0000-000000000000" ? nil : uuid.uuidString
    }

    /// `volumeUUID` of the volume a path is on.
    nonisolated static func volumeUUID(of url: URL) -> String? {
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        return volumeUUID(descriptor)
    }

    /// File I/O off the main thread. Writes a temporary file, then moves it into place only if nothing
    /// is there yet: complete files only, and never replacing a file someone else put there meanwhile.
    @concurrent
    nonisolated static func write(_ data: Data, to url: URL) async throws {
        let (partial, _) = try await writePartial(data, for: url)
        try await publish(partial, to: url)
    }

    /// First half of `write`: the complete temporary file next to `url` and its identity. The identity
    /// stays the same when `publish` renames it, so it can be recorded as Wallglobe's before the file
    /// appears under its real name (a crash in between leaves no unrecorded file).
    @concurrent
    nonisolated static func writePartial(_ data: Data, for url: URL) async throws -> (partial: URL, identity: String) {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let partial = partialURL(for: url)
        do {
            try data.write(to: partial, options: .withoutOverwriting)
            guard let identity = fileIdentity(partial) else { throw CocoaError(.fileWriteUnknown) }
            return (partial, identity)
        } catch {
            unlinkFile(partial)
            throw error
        }
    }

    /// Second half of `write`: moves the temporary file into place, or removes it if that fails.
    @concurrent
    nonisolated static func publish(_ partial: URL, to url: URL) async throws {
        do { try moveIntoPlace(partial, url) } catch {
            unlinkFile(partial)
            throw error
        }
    }

    /// `.<name>.<UUID>.partial` next to the file.
    nonisolated static func partialURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).\(UUID().uuidString).partial")
    }

    /// Removes a temporary file of our own. `unlink` never removes a folder, and removes a link, not its target.
    nonisolated static func unlinkFile(_ url: URL) {
        _ = unlink(url.path(percentEncoded: false))
    }

    /// Deletes files Wallglobe wrote (path → identity) off the main thread; returns the paths removed.
    @concurrent
    nonisolated static func removeOwnFiles(_ files: [String: String]) async -> Set<String> {
        Set(files.filter { removeOwnFile(URL(filePath: $0.key), identity: $0.value) }.keys)
    }

    /// A private folder (0700) next to the files, where a file is moved before it is checked and deleted.
    nonisolated static let trashName = ".wallglobe-trash"

    /// Deletes a file Wallglobe wrote – only if the path still is that very file (`identity`, see
    /// `fileIdentity`) and a regular file. Never recursive: a folder or link is never removed.
    /// Checking and then deleting by name would leave a gap in which another file could take the name.
    /// So the entry is first moved (atomically, relative to the open folder) into `trashName` as
    /// `<name>.<UUID>` and checked there: only the recorded file is deleted, anything else is put back (see
    /// `restore`). `beforeMoving` and `ignoresOwnership` are for tests.
    @discardableResult
    nonisolated static func removeOwnFile(
        _ url: URL, identity: String, beforeMoving: () -> Void = {}, ignoresOwnership: (Int32) -> Bool = volumeIgnoresOwnership
    ) -> Bool {
        let folder = open(url.deletingLastPathComponent().path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return false }
        defer { close(folder) }
        let name = url.lastPathComponent
        // Nothing is moved unless it looks like the recorded file
        guard isFile(name, in: folder, identity: identity), let trash = openTrash(in: folder, ignoresOwnership: ignoresOwnership)
        else { return false }
        defer {
            close(trash)
            _ = unlinkat(folder, trashName, AT_REMOVEDIR)  // only removed when empty
        }
        beforeMoving()
        let staged = "\(name).\(UUID().uuidString)"
        guard renameExclusive(folder, name, trash, staged) == 0 else { return false }
        if isFile(staged, in: trash, identity: identity) { return unlinkat(trash, staged, 0) == 0 }
        // Another file took the name meanwhile: it goes back, untouched
        restore(staged, from: trash, to: folder)
        return false
    }

    /// Puts an entry of the trash back into the folder under its name (`<name>.<UUID>` → `<name>`, never
    /// replacing anything). If that name is taken meanwhile, it gets a name of its own next to it –
    /// `<name> (recovered <time>).<extension>` – rather than staying hidden in the trash.
    @discardableResult
    nonisolated private static func restore(_ staged: String, from trash: Int32, to folder: Int32) -> Bool {
        let name = originalName(ofStaged: staged)
        if renameExclusive(trash, staged, folder, name) == 0 { return true }
        guard errno == EEXIST else {
            let code = errno
            log.error("Could not put a file back from \(trashName, privacy: .public): \(code, privacy: .public)")
            return false
        }
        let ext = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        let now = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: .now)
        let stamp = String(
            format: "%04d-%02d-%02d %02d.%02d.%02d", now.year ?? 0, now.month ?? 0, now.day ?? 0, now.hour ?? 0, now.minute ?? 0,
            now.second ?? 0)
        for attempt in 0..<10 {
            let suffix = attempt == 0 ? stamp : "\(stamp)-\(attempt + 1)"
            let recovered = ext.isEmpty ? "\(stem) (recovered \(suffix))" : "\(stem) (recovered \(suffix)).\(ext)"
            if renameExclusive(trash, staged, folder, recovered) == 0 {
                log.notice("A file from \(trashName, privacy: .public) was put back under another name: its name was taken")
                return true
            }
            guard errno == EEXIST else { break }
        }
        let code = errno
        log.error("Could not put a file back from \(trashName, privacy: .public): \(code, privacy: .public)")
        return false
    }

    /// `<name>.<UUID>` → `<name>`; anything else (not staged by this version) keeps its name.
    nonisolated static func originalName(ofStaged staged: String) -> String {
        guard let dot = staged.lastIndex(of: "."), dot != staged.startIndex,
            UUID(uuidString: String(staged[staged.index(after: dot)...])) != nil
        else { return staged }
        return String(staged[..<dot])
    }

    /// Puts back what a crash or forced quit left in the folder's trash (between moving a file there and
    /// deleting or restoring it) – nothing in it is deleted, since it can't be told apart from a file
    /// that took the name. Then removes the trash if it is empty.
    @concurrent
    nonisolated static func recoverTrash(
        in folderURL: URL, ignoresOwnership: @Sendable (Int32) -> Bool = volumeIgnoresOwnership
    ) async {
        let folder = open(folderURL.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return }
        defer { close(folder) }
        guard let trash = openTrash(in: folder, create: false, ignoresOwnership: ignoresOwnership) else { return }
        defer {
            close(trash)
            _ = unlinkat(folder, trashName, AT_REMOVEDIR)
        }
        let names =
            (try? FileManager.default.contentsOfDirectory(atPath: folderURL.appending(path: trashName).path(percentEncoded: false))) ?? []
        for name in names { restore(name, from: trash, to: folder) }
    }

    /// Whether `name` in the open folder is a regular file with this identity (links are not followed).
    nonisolated private static func isFile(_ name: String, in folder: Int32, identity: String) -> Bool {
        !isLegacyIdentity(identity) && self.identity(of: name, in: folder) == identity
    }

    /// Opens (or creates) `trashName` in the open folder – never a link, only a real folder, and one of this
    /// user that nobody else can access unless the volume doesn't keep ownership and permissions at all
    /// (exFAT and FAT drives: there every file looks like the user's, with made-up permissions). A trash
    /// created here that fails the checks is removed again (if empty).
    nonisolated private static func openTrash(in folder: Int32, create: Bool = true, ignoresOwnership: (Int32) -> Bool) -> Int32? {
        var created = false
        if create {
            if mkdirat(folder, trashName, 0o700) == 0 { created = true } else if errno != EEXIST { return nil }
        }
        let trash = openat(folder, trashName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var info = stat()
        guard trash >= 0, fstat(trash, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
            ignoresOwnership(trash) || (info.st_uid == geteuid() && info.st_mode & 0o077 == 0)
        else {
            if trash >= 0 { close(trash) }
            if created { _ = unlinkat(folder, trashName, AT_REMOVEDIR) }  // never a link: only removes a folder
            return nil
        }
        return trash
    }

    /// Whether the volume of an open file ignores ownership (an external drive with "Ignore ownership on
    /// this volume", or a file system without owners such as exFAT and FAT).
    nonisolated static func volumeIgnoresOwnership(_ descriptor: Int32) -> Bool {
        var info = statfs()
        guard fstatfs(descriptor, &info) == 0 else { return false }
        if info.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0 { return true }
        let type = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return ["msdos", "exfat"].contains(type)
    }

    /// Removes temporary files (`.<own name>.<UUID>.partial`) a crash or a forced quit left behind while
    /// writing. Only files older than `minimumAge` – a younger one may still be written right now
    /// (downloads start at launch, too). Other files are never touched.
    @concurrent
    nonisolated static func removeStalePartials(in folder: URL, minimumAge: TimeInterval = 10 * 60, now: Date = .now) async {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        for name in names where isStalePartial(name) {
            let url = folder.appending(path: name)
            var info = stat()
            guard lstat(url.path(percentEncoded: false), &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            guard now.timeIntervalSince(modified) >= minimumAge, let identity = fileIdentity(url) else { continue }
            removeOwnFile(url, identity: identity)
        }
    }

    /// `.2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg.<UUID>.partial`
    nonisolated static func isStalePartial(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".partial") else { return false }
        let inner = name.dropFirst().dropLast(".partial".count)
        guard let dot = inner.lastIndex(of: "."), UUID(uuidString: String(inner[inner.index(after: dot)...])) != nil else {
            return false
        }
        return isOwnFileName(String(inner[..<dot]))
    }

    /// Moves a complete temporary file to its place – only if nothing is there yet.
    nonisolated static func moveIntoPlace(_ partial: URL, _ url: URL) throws {
        guard renameExclusive(AT_FDCWD, partial.path(percentEncoded: false), AT_FDCWD, url.path(percentEncoded: false)) == 0 else {
            throw CocoaError(errno == EEXIST ? .fileWriteFileExists : .fileWriteUnknown)
        }
    }

    /// Renames only if nothing has the new name (`renameatx_np` with `RENAME_EXCL`; -1 and `errno` `EEXIST`
    /// if taken). exFAT and FAT drives don't support that: there the name is first reserved with an empty
    /// file of our own (`O_EXCL`, which fails if anything is there), and the entry is renamed over it only
    /// while it is still that placeholder. Such drives keep no owners or permissions, so anyone could
    /// change their files anyway; the placeholder keeps the user's own files (and Wallglobe's other
    /// writers) from being replaced.
    nonisolated static func renameExclusive(_ fromFolder: Int32, _ from: String, _ toFolder: Int32, _ to: String) -> Int32 {
        if renameatx_np(fromFolder, from, toFolder, to, UInt32(RENAME_EXCL)) == 0 { return 0 }
        guard errno == ENOTSUP || errno == EINVAL else { return -1 }
        let reserved = openat(toFolder, to, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard reserved >= 0 else { return -1 }
        var placeholder = stat()
        let described = fstat(reserved, &placeholder) == 0
        close(reserved)
        func isPlaceholder() -> Bool {
            var info = stat()
            return described && fstatat(toFolder, to, &info, AT_SYMLINK_NOFOLLOW) == 0 && (info.st_mode & S_IFMT) == S_IFREG
                && info.st_size == 0 && info.st_dev == placeholder.st_dev && info.st_ino == placeholder.st_ino
                && info.st_birthtimespec.tv_sec == placeholder.st_birthtimespec.tv_sec
                && info.st_birthtimespec.tv_nsec == placeholder.st_birthtimespec.tv_nsec
        }
        guard isPlaceholder() else {
            errno = EEXIST
            return -1
        }
        if renameat(fromFolder, from, toFolder, to) == 0 { return 0 }
        let code = errno
        if isPlaceholder() { _ = unlinkat(toFolder, to, 0) }
        errno = code
        return -1
    }

    /// The names in a folder, listed off the main thread (it may be on a network drive). Empty if unreadable.
    @concurrent
    nonisolated static func fileNames(in folder: URL) async -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? [])
    }

    /// Reads a whole file off the main thread.
    @concurrent
    nonisolated static func read(_ url: URL) async throws -> Data {
        try Data(contentsOf: url)
    }

    /// Copies a file atomically: an existing target is replaced by the complete copy or left untouched.
    @concurrent
    nonisolated static func copy(_ source: URL, to target: URL) async throws {
        try Data(contentsOf: source).write(to: target, options: .atomic)
    }

    /// Reads and scales an image off the main thread. Files are read by ImageIO directly (no full copy in
    /// memory); images above 60 megapixels are refused.
    @concurrent
    nonisolated static func thumbnail(of file: URL?, data: Data?, maxPixel: Int) async -> CGImage? {
        let source: CGImageSource? =
            if let data { CGImageSourceCreateWithData(data as CFData, nil) } else {
                file.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
            }
        guard let source,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0, width * height <= WallpaperClient.maxImageArea
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary)
    }
}

/// A connected display as the store sees it: its stable key (see `Desktop.key`), its number while it is
/// connected (see `Desktop.number`) and its name.
struct DesktopScreen {
    let key: String
    let number: CGDirectDisplayID
    let name: String
    /// The system's screen behind it (`nil` for screens of a test desktop).
    var screen: NSScreen? = nil
}

/// The screens and their wallpapers – the system's (`SystemDesktop`), or a stand-in in tests, which must
/// never change the real desktop.
protocol DesktopEnvironment: AnyObject {
    /// Main display first.
    var screens: [DesktopScreen] { get }
    func imageURL(for screen: DesktopScreen) -> URL?
    func setImageURL(_ url: URL, for screen: DesktopScreen) throws
}

final class SystemDesktop: DesktopEnvironment {
    var screens: [DesktopScreen] {
        NSScreen.screens.map {
            DesktopScreen(key: Desktop.key(of: $0), number: Desktop.number(of: $0), name: $0.localizedName, screen: $0)
        }
    }

    func imageURL(for screen: DesktopScreen) -> URL? {
        screen.screen.flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }
    }

    func setImageURL(_ url: URL, for screen: DesktopScreen) throws {
        guard let nsScreen = screen.screen else { return }
        let options: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
            .allowClipping: true,
        ]
        try NSWorkspace.shared.setDesktopImageURL(url, for: nsScreen, options: options)
    }
}
