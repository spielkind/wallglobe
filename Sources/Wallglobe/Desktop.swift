import AppKit
import UniformTypeIdentifiers
import os

nonisolated let log = Logger(subsystem: "io.github.spielkind.wallglobe", category: "app")

/// Where tests steer `Desktop`'s file operations, per task. A nonisolated type: the members `@TaskLocal`
/// generates must not take the package's default main-actor isolation.
nonisolated enum FileTestSeams {
    /// Tests take the path of drives without `RENAME_EXCL` (exFAT, FAT) with this set.
    @TaskLocal static var withoutExclusiveRename = false
    /// Tests make copying a file's metadata fail with this set.
    @TaskLocal static var failMetadataCopy = false
    /// Tests act here: right after a file was put back by copying (`putBack`), before its original goes.
    @TaskLocal static var afterExclusiveCopy: (@Sendable () -> Void)?
    /// Tests hold the check of downloaded images (`WallpaperStore.fileStates`) before it, look at it while it
    /// runs (synchronously, on its thread) and hold it after it.
    @TaskLocal static var beforeCachedImageCheck: (@Sendable () async -> Void)?
    @TaskLocal static var duringCachedImageCheck: (@Sendable () -> Void)?
    @TaskLocal static var afterCachedImageCheck: (@Sendable () async -> Void)?
    /// Tests hold the cleanup's deletion here (`Desktop.removeOwnFiles`), before anything is deleted.
    @TaskLocal static var beforeDeleting: (@Sendable () async -> Void)?
}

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
    /// pictures that definitely no longer exist (`isGone`) and Wallglobe's own images in its folder(s). Everything
    /// else – including Apple pictures and pictures the sandbox can't see – was chosen by the user.
    /// A screen whose wallpaper can't be read (`nil`) is left alone: it may show anything.
    nonisolated static func isReplaceable(_ url: URL?, ownFolders: [URL]) -> Bool {
        guard let url else { return false }
        if isDefaultWallpaper(url) || isGone(url) { return true }
        let folder = url.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
        let inOwnFolder = ownFolders.contains { $0.standardizedFileURL.path(percentEncoded: false) == folder }
        return inOwnFolder && isOwnFileName(url.lastPathComponent, includingLegacy: true)
    }

    /// Only "no such file" counts – inside the sandbox, files the app may not read also look absent.
    nonisolated static func isMissing(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) != 0 && errno == ENOENT
    }

    /// Gone for good: missing on a drive that is there. On one that isn't mounted right now (a network share
    /// after wake) the picture looks just as missing, and is the user's choice all the same: the nearest
    /// folder still there decides (see `isGone(nearestFolder:…)`), with links resolved. Anything that can't be
    /// looked at keeps it the user's.
    nonisolated static func isGone(_ url: URL) -> Bool {
        guard isMissing(url) else { return false }
        // Without a trailing slash, which would make `lstat` follow a link
        func path(_ url: URL) -> String {
            let path = url.path(percentEncoded: false)
            return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }
        let parent = url.standardizedFileURL.deletingLastPathComponent()
        var folder = parent
        var info = stat()
        while lstat(path(folder), &info) != 0 {
            guard errno == ENOENT, folder.pathComponents.count > 1 else { return false }
            folder = folder.deletingLastPathComponent()
        }
        // A link (`~/NAS` → `/Volumes/NAS`) is judged by where it leads
        guard let resolved = realpath(path(folder), nil) else { return false }
        let target = String(cString: resolved)
        free(resolved)
        var resolvedInfo = stat(), volume = statfs(), volumes = stat()
        guard stat(target, &resolvedInfo) == 0, statfs(target, &volume) == 0 else { return false }
        let type = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return isGone(
            nearestFolder: target, isParent: path(folder) == path(parent),
            fileSystem: type, device: resolvedInfo.st_dev, volumesDevice: lstat("/Volumes", &volumes) == 0 ? volumes.st_dev : nil)
    }

    /// For a missing picture, from the nearest folder still there (links resolved): an automounter's folder
    /// (/net, /Network, …) may stand for a share that isn't reachable. Under /Volumes only the picture's own
    /// folder on a mounted drive tells it is gone – an unmounted share may leave its empty mount folder
    /// behind, and another drive of the same name ("NO NAME", "Untitled") may be mounted in its place.
    nonisolated static func isGone(nearestFolder: String, isParent: Bool, fileSystem: String, device: dev_t, volumesDevice: dev_t?)
        -> Bool
    {
        if fileSystem == "autofs" { return false }
        let parts = nearestFolder.split(separator: "/")
        guard parts.first == "Volumes" else { return true }
        guard parts.count > 1, isParent, let volumesDevice else { return false }
        return device != volumesDevice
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

    /// One spelling per path, for the record of Wallglobe's files and everything compared with it: `/var`,
    /// `/tmp` and `/etc` are links to their `/private` folders, and Foundation drops or keeps `/private`
    /// depending on whether the file exists (`standardizedFileURL`). Always with `/private`, without I/O.
    nonisolated static func canonicalPath(_ url: URL) -> String {
        let path = url.standardized.path(percentEncoded: false)
        for alias in ["/var", "/tmp", "/etc"] where path == alias || path.hasPrefix(alias + "/") { return "/private" + path }
        return path
    }

    /// Whether two paths name the same file right now (links are not followed).
    nonisolated static func isSameFile(_ a: String, _ b: String) -> Bool {
        var first = stat(), second = stat()
        return lstat(a, &first) == 0 && lstat(b, &second) == 0 && (first.st_mode & S_IFMT) == S_IFREG && first.st_dev == second.st_dev
            && first.st_ino == second.st_ino
    }

    /// The hash of the image id in one of our file names (`…-<hash>_uhd.jpg`).
    nonisolated static func nameHash(_ name: String) -> String? {
        (try? /-([0-9a-f]{8})_(?:uhd|hd)(?:\.jpg|_dim\.heic)$/.firstMatch(in: name)).flatMap { $0.map { String($0.output.1) } }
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
    /// FAT reuses them at once), so the volume's UUID and the file's creation time are part of it. All of it
    /// comes from one open descriptor, so it describes one file. A volume without a UUID (or one that can't
    /// be read right now) gives `-`: such an identity is "unknown" (see `allowsDeletion`).
    nonisolated static func fileIdentity(_ url: URL) -> String? { identities(url)?.current }

    /// The identity and the one versions before 0.4.0 recorded (`<device>:<file number>`), of one file.
    nonisolated static func identities(_ url: URL) -> (current: String, legacy: String)? {
        let file = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        return identities(of: file)
    }

    /// `fileIdentity` of `name` in an open folder (links are not followed).
    nonisolated static func identity(of name: String, in folder: Int32) -> String? {
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        return identities(of: file)?.current
    }

    /// Both identities of an open regular file.
    nonisolated static func identities(of file: Int32) -> (current: String, legacy: String)? {
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let birth = info.st_birthtimespec
        return ("\(volumeUUID(file) ?? unknownVolume)/\(info.st_ino)/\(birth.tv_sec).\(birth.tv_nsec)", "\(info.st_dev):\(info.st_ino)")
    }

    nonisolated static let unknownVolume = "-"

    /// Identities recorded by versions before 0.4.0 (`<device>:<file number>`): the device number may belong
    /// to another drive by now.
    nonisolated static func isLegacyIdentity(_ identity: String) -> Bool { !identity.contains("/") }

    /// Only an identity with a known volume can prove that a file is still the one Wallglobe wrote – not a
    /// legacy one, and not one of a volume without a UUID.
    nonisolated static func allowsDeletion(_ identity: String) -> Bool {
        !isLegacyIdentity(identity) && !identity.hasPrefix(unknownVolume + "/")
    }

    /// The UUID of the volume an open file is on (`nil` if it has none, e.g. some network shares, or it
    /// can't be read). Asked of the file's own descriptor: the volume's root folder is usually out of the
    /// App Sandbox's reach on an external drive (only the chosen folder is).
    nonisolated static func volumeUUID(_ descriptor: Int32) -> String? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_UUID)
        var buffer = [UInt8](repeating: 0, count: 64)
        guard fgetattrlist(descriptor, &request, &buffer, buffer.count, 0) == 0 else { return nil }
        // A 4-byte length, then the UUID
        let uuid = buffer.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: 4, as: uuid_t.self)) }
        return uuid.uuidString == "00000000-0000-0000-0000-000000000000" ? nil : uuid.uuidString
    }

    /// `volumeUUID` of the volume a path is on.
    nonisolated static func volumeUUID(of url: URL) -> String? {
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        return volumeUUID(descriptor)
    }

    /// A downloaded image that can be used: a regular, non-empty file with our naming scheme that is
    /// complete (a JPEG with its end marker, a HEIC with its file type box) or still the file Wallglobe
    /// recorded writing (`recorded`). What a crash left half-written counts as missing – and isn't deleted
    /// for that: it isn't known to be ours.
    nonisolated static func isCachedImage(_ url: URL, recorded: String?) -> Bool {
        guard isOwnFileName(url.lastPathComponent) else { return false }
        let file = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0 else { return false }
        if isComplete(file, size: info.st_size, heic: url.lastPathComponent.hasSuffix(".heic")) { return true }
        guard let recorded, let ids = identities(of: file) else { return false }
        return isLegacyIdentity(recorded) ? ids.legacy == recorded : ids.current == recorded
    }

    /// Like `WallpaperClient.isCompleteJPEG`: the end marker within the last 16 bytes.
    nonisolated private static func isComplete(_ file: Int32, size: off_t, heic: Bool) -> Bool {
        var head = [UInt8](repeating: 0, count: 12)
        guard size >= 12, pread(file, &head, 12, 0) == 12 else { return false }
        if heic { return head[4..<8].elementsEqual("ftyp".utf8) }
        let count = Int(min(size, 16))
        var tail = [UInt8](repeating: 0, count: count)
        guard head[0] == 0xFF, head[1] == 0xD8, pread(file, &tail, count, size - off_t(count)) == count else { return false }
        return zip(tail, tail.dropFirst()).contains { $0 == 0xFF && $1 == 0xD9 }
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
        let file = open(partial.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard file >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(file) }
        do {
            // On the disk before it is recorded as Wallglobe's: a recorded file is never garbage after a power loss
            try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: data)
            guard fullSync(file), let ids = identities(of: file) else { throw CocoaError(.fileWriteUnknown) }
            return (partial, ids.current)
        } catch {
            unlinkFile(partial)
            throw error
        }
    }

    /// The identity of a file written by other means (ImageIO), once it is on the disk (see `writePartial`).
    nonisolated static func syncedIdentity(_ url: URL) -> String? {
        let file = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        return fullSync(file) ? identities(of: file)?.current : nil
    }

    /// Second half of `write`: moves the temporary file into place, or removes it if that fails. Never
    /// replaces anything at `url` (`CocoaError.fileWriteFileExists`). Returns the identity of the file under
    /// its name if it isn't the temporary file's: on exFAT and FAT drives, which can't rename without
    /// replacing (`RENAME_EXCL`), the bytes are copied into a new file instead (see `copyExclusive`).
    @discardableResult
    @concurrent
    nonisolated static func publish(_ partial: URL, to url: URL) async throws -> String? {
        defer { unlinkFile(partial) }  // gone already once renamed
        let from = partial.path(percentEncoded: false), to = url.path(percentEncoded: false)
        if exclusiveRename(AT_FDCWD, from, AT_FDCWD, to) == 0 { return nil }
        guard lacksExclusiveRename(errno) else { throw CocoaError(errno == EEXIST ? .fileWriteFileExists : .fileWriteUnknown) }
        let source = open(from, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        let folder = open(url.deletingLastPathComponent().path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer {
            if source >= 0 { close(source) }
            if folder >= 0 { close(folder) }
        }
        guard source >= 0, folder >= 0 else { throw CocoaError(.fileWriteUnknown) }
        return try copyExclusive(from: source, to: folder, name: url.lastPathComponent).identity
    }

    /// `renameatx_np` with `RENAME_EXCL`: renames only if nothing has the new name.
    nonisolated private static func exclusiveRename(_ fromFolder: Int32, _ from: String, _ toFolder: Int32, _ to: String) -> Int32 {
        if FileTestSeams.withoutExclusiveRename {
            errno = ENOTSUP
            return -1
        }
        return renameatx_np(fromFolder, from, toFolder, to, UInt32(RENAME_EXCL))
    }

    /// exFAT and FAT drives don't support `RENAME_EXCL`.
    nonisolated private static func lacksExclusiveRename(_ code: Int32) -> Bool { code == ENOTSUP || code == EINVAL }

    /// Copies an open file into a new file `name` in the open folder, created with `O_EXCL` – it fails if
    /// anything has that name, so nothing is ever replaced – and flushed to the disk. Returns the identity
    /// of the copy, from its own descriptor. A copy that fails halfway is removed only if it can be proven
    /// to be that copy (`removeOwnFile`); otherwise it stays, and as an incomplete file it is never taken for
    /// an image (`isCachedImage`) and, not being recorded, never deleted.
    /// `metadata`: also the extended attributes and dates, permissions and flags (as far as the drive keeps
    /// them) – for putting back a file of the user's.
    /// Returns whether the metadata was copied, too.
    nonisolated static func copyExclusive(from source: Int32, to folder: Int32, name: String, metadata: Bool = false) throws -> (
        identity: String, metadataCopied: Bool
    ) {
        let target = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard target >= 0 else { throw CocoaError(errno == EEXIST ? .fileWriteFileExists : .fileWriteUnknown) }
        defer { close(target) }
        if fcopyfile(source, target, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 {
            let metadataCopied =
                !metadata
                || (!FileTestSeams.failMetadataCopy
                    && fcopyfile(source, target, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_STAT)) == 0)
            if fullSync(target), let ids = identities(of: target) { return (ids.current, metadataCopied) }
        }
        if let ids = identities(of: target) { removeOwnFile(in: folder, name: name, identity: ids.current) }
        throw CocoaError(.fileWriteUnknown)
    }

    /// `fsync` only hands the data to the drive, which may keep it in its cache; `F_FULLFSYNC` asks the drive
    /// to write it, too. Not every file system supports it – then `fsync`.
    nonisolated static func fullSync(_ descriptor: Int32) -> Bool {
        fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0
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
        await FileTestSeams.beforeDeleting?()
        return Set(files.filter { removeOwnFile(URL(filePath: $0.key), identity: $0.value) }.keys)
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
        _ url: URL, identity: String, beforeMoving: () -> Void = {}, beforeRestoring: () -> Void = {},
        ignoresOwnership: (Int32) -> Bool = volumeIgnoresOwnership
    ) -> Bool {
        let folder = open(url.deletingLastPathComponent().path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return false }
        defer { close(folder) }
        return removeOwnFile(
            in: folder, name: url.lastPathComponent, identity: identity, beforeMoving: beforeMoving, beforeRestoring: beforeRestoring,
            ignoresOwnership: ignoresOwnership)
    }

    /// `removeOwnFile` for `name` in an open folder.
    @discardableResult
    nonisolated static func removeOwnFile(
        in folder: Int32, name: String, identity: String, beforeMoving: () -> Void = {}, beforeRestoring: () -> Void = {},
        ignoresOwnership: (Int32) -> Bool = volumeIgnoresOwnership
    ) -> Bool {
        // Nothing is moved unless it looks like the recorded file
        guard isFile(name, in: folder, identity: identity), let trash = openTrash(in: folder, ignoresOwnership: ignoresOwnership)
        else { return false }
        defer {
            close(trash)
            _ = unlinkat(folder, trashName, AT_REMOVEDIR)  // only removed when empty
        }
        beforeMoving()
        let staged = "\(name).\(UUID().uuidString)"
        guard stage(name, from: folder, to: trash, as: staged) else { return false }
        if isFile(staged, in: trash, identity: identity) { return unlinkat(trash, staged, 0) == 0 }
        // Another file took the name meanwhile: it goes back, untouched
        beforeRestoring()
        restore(staged, from: trash, to: folder)
        return false
    }

    /// Whether the folder has a file with the content of the open file under `name` or a "recovered" name of
    /// it (`<stem> (recovered …)<.ext>`) – compared by size, then byte by byte, up to `Library.maxScanBytes`.
    nonisolated private static func hasCopy(of source: Int32, named name: String, in folder: Int32) -> Bool {
        var info = stat()
        guard fstat(source, &info) == 0, info.st_size <= Library.maxScanBytes else { return false }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(folder, F_GETPATH, &path) == 0 else { return false }
        let ext = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        let names =
            (try? FileManager.default.contentsOfDirectory(
                atPath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))) ?? []
        let candidates = names.filter {
            $0 == name || ($0.hasPrefix("\(stem) (recovered ") && (ext.isEmpty ? $0.hasSuffix(")") : $0.hasSuffix(").\(ext)")))
        }
        return candidates.contains { candidate in
            let file = openat(folder, candidate, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { return false }
            defer { close(file) }
            var other = stat()
            guard fstat(file, &other) == 0, (other.st_mode & S_IFMT) == S_IFREG, other.st_size == info.st_size else { return false }
            var offset: off_t = 0
            var a = [UInt8](repeating: 0, count: 1 << 16), b = [UInt8](repeating: 0, count: 1 << 16)
            while offset < info.st_size {
                let count = pread(source, &a, a.count, offset)
                guard count > 0, pread(file, &b, count, offset) == count, a[..<count] == b[..<count] else { return false }
                offset += off_t(count)
            }
            return true
        }
    }

    /// Moves an entry into the trash under a fresh `<name>.<UUID>`. Without `RENAME_EXCL` (exFAT, FAT) a
    /// plain rename – only if nothing has that name in the trash, which nothing else uses.
    nonisolated private static func stage(_ name: String, from folder: Int32, to trash: Int32, as staged: String) -> Bool {
        if exclusiveRename(folder, name, trash, staged) == 0 { return true }
        guard lacksExclusiveRename(errno) else { return false }
        var info = stat()
        guard fstatat(trash, staged, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { return false }
        return renameat(folder, name, trash, staged) == 0
    }

    /// Moves an entry of the trash back to `name` in the folder, never replacing anything (-1 and `errno`
    /// `EEXIST` if the name is taken). Without `RENAME_EXCL` (exFAT, FAT) a regular file is copied into a new
    /// file under that name (`copyExclusive`), and its entry in the trash removed if it still is the one copied.
    /// `original`: the name the entry had – a copy of it that is there already (under that name or a
    /// "recovered" one, e.g. from a launch whose copy lacked the metadata) isn't made again: -1 and `errno`
    /// `EALREADY`, the entry stays in the trash.
    nonisolated private static func putBack(
        _ staged: String, from trash: Int32, to folder: Int32, as name: String, original: String
    ) -> Int32 {
        if exclusiveRename(trash, staged, folder, name) == 0 { return 0 }
        guard lacksExclusiveRename(errno) else { return -1 }
        let source = openat(trash, staged, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard source >= 0 else { return -1 }
        defer { close(source) }
        var copied = stat()
        guard fstat(source, &copied) == 0, (copied.st_mode & S_IFMT) == S_IFREG else {
            errno = ENOTSUP
            return -1
        }
        if hasCopy(of: source, named: original, in: folder) {
            errno = EALREADY
            return -1
        }
        let copy: (identity: String, metadataCopied: Bool)
        do { copy = try copyExclusive(from: source, to: folder, name: name, metadata: true) } catch {
            errno = (error as? CocoaError)?.code == .fileWriteFileExists ? EEXIST : EIO
            return -1
        }
        FileTestSeams.afterExclusiveCopy?()
        // The copy lacks the original's metadata (extended attributes, dates): the original stays in the
        // trash and is put back again at the next launch, under a "recovered" name next to the copy
        guard copy.metadataCopied else {
            log.error("A file was put back from \(trashName, privacy: .public) without its metadata; the original is kept")
            return 0
        }
        // The original goes only while the name provably still is the copy; if another file took it
        // meanwhile, the original stays and is put back under another name
        guard identity(of: name, in: folder) == copy.identity else {
            errno = EEXIST
            return -1
        }
        var info = stat()
        if fstatat(trash, staged, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == copied.st_dev, info.st_ino == copied.st_ino,
            info.st_birthtimespec.tv_sec == copied.st_birthtimespec.tv_sec, info.st_birthtimespec.tv_nsec == copied.st_birthtimespec.tv_nsec
        {
            _ = unlinkat(trash, staged, 0)
        }
        return 0
    }

    /// Puts an entry of the trash back into the folder under its name (`<name>.<UUID>` → `<name>`, never
    /// replacing anything). If that name is taken meanwhile, it gets a name of its own next to it –
    /// `<name> (recovered <time>).<extension>` – rather than staying hidden in the trash.
    @discardableResult
    nonisolated private static func restore(_ staged: String, from trash: Int32, to folder: Int32) -> Bool {
        let name = originalName(ofStaged: staged)
        if putBack(staged, from: trash, to: folder, as: name, original: name) == 0 { return true }
        if errno == EALREADY {
            log.notice("A file in \(trashName, privacy: .public) is next to it already; it stays in the trash")
            return false
        }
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
            if putBack(staged, from: trash, to: folder, as: recovered, original: name) == 0 {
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
        allowsDeletion(identity) && self.identity(of: name, in: folder) == identity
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

    /// Reads and scales an image off the main thread, at least `width` pixels wide where the image allows. Files
    /// are read by ImageIO directly (no full copy in memory); images above 60 megapixels are refused.
    ///
    /// A JPEG is decoded at a reduced size by the decoder itself (1/2, 1/4 or 1/8): ImageIO's scaled thumbnails
    /// draw through Core Graphics, which keeps a copy of each in its image cache – about 1.5 MB per preview,
    /// a dozen of them long after the previews were released.
    @concurrent
    nonisolated static func thumbnail(of file: URL?, data: Data?, width target: Int) async -> CGImage? {
        let source: CGImageSource? =
            if let data { CGImageSourceCreateWithData(data as CFData, nil) } else {
                file.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
            }
        guard let source,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0, width * height <= WallpaperClient.maxImageArea
        else { return nil }
        let upright = (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1
        if CGImageSourceGetType(source) as String? == UTType.jpeg.identifier, upright {
            let factor = [8, 4, 2].first { width / $0 >= target } ?? 1
            return CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceSubsampleFactor: factor, kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        // Other formats (and rotated JPEGs) as a thumbnail
        return CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: target,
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
