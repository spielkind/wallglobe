import AppKit
import Foundation
import Testing

@testable import Wallglobe

@Suite @MainActor struct ImageRepositoryTests {
    /// A sandbox whose store starts with a chosen folder ("Custom").
    private func customFolder(_ sandbox: TestSandbox, _ name: String = "Custom") throws -> URL {
        let folder = sandbox.directory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func choose(_ folder: URL, in sandbox: TestSandbox) throws {
        sandbox.defaults.set(try folder.bookmarkData(options: .withSecurityScope), forKey: "folderBookmark")
    }

    @Test func aFileHandedOutBeforeAFolderChangeIsOutdated() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        try choose(try customFolder(sandbox), in: sandbox)
        let a = sample("a")
        let store = sandbox.store(feed: [a])
        store.startWork()
        let before = try #require(await store.images.image(a))
        #expect(store.images.isCurrent(before))

        store.resetFolder()
        #expect(!store.images.isCurrent(before))
        let after = try #require(await store.images.image(a))
        #expect(store.images.isCurrent(after) && after.url.path == sandbox.file(a).path)
    }

    @Test func cleanupKeepsAFileUntilNobodyHoldsIt() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        await store.waitForLibrary()
        store.retention = .current
        await store.cleanUpAndWait()
        var held = await store.images.image(sample("old", day: "2001-01-01"))
        let file = try #require(held?.url)
        await store.cleanUpAndWait()
        #expect(!Desktop.isMissing(file))
        withExtendedLifetime(held) {}

        held = nil
        await store.cleanUpAndWait()
        #expect(Desktop.isMissing(file))
    }

    /// The variants are ready when the folder changes: what is remembered must not lead back to the old one.
    @Test func aDimmingSwitchDuringAFolderChangeRemembersNoFileInTheOldFolder() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = try customFolder(sandbox)
        try choose(custom, in: sandbox)
        let a = sample("a")
        let store = sandbox.store(feed: [a], image: try testJPEG())
        store.startWork()
        #expect(await store.applyNewest())
        let gate = Gate()
        defer { gate.open() }
        store.beforeDimmingBookkeeping = { await gate.wait() }
        defer { store.beforeDimmingBookkeeping = nil }
        store.dimInDarkMode = true
        try #require(await eventually { gate.isWaiting })
        store.resetFolder()
        gate.open()
        let dimmed = sandbox.folder.appending(path: Desktop.dimmedName(a.fileName(uhd: true)))
        #expect(await eventually { sandbox.desktop.images["display-0"]?.path == dimmed.path })
        await store.folderWork?.value
        #expect(await eventually { store.prefs.string(.appliedPath) == dimmed.path })
        #expect(!store.prefs.screenFiles.values.contains { $0.hasPrefix(custom.path) })
    }
}

/// Every access to a chosen folder that was started is stopped once, and not while it is needed.
@Suite @MainActor struct FolderAccessTests {
    private func start(_ sandbox: TestSandbox, client: any WallpaperService) throws -> (store: WallpaperStore, custom: URL) {
        let custom = sandbox.directory.appending(path: "Disk/Custom", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        sandbox.defaults.set(try custom.bookmarkData(options: .withSecurityScope), forKey: "folderBookmark")
        let store = sandbox.store(client: client)
        store.startWork()
        #expect(sandbox.system.folderAccess.open(custom) == 1)
        return (store, custom)
    }

    @Test func choosingAnotherFolderAndResettingItEndTheAccess() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let access = sandbox.system.folderAccess
        let (store, custom) = try start(sandbox, client: ScriptedService())
        let other = sandbox.directory.appending(path: "Other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        sandbox.system.panelAnswer = other
        await store.chooseFolder()
        #expect(ImageRepository.isSameFolder(store.folder, other))
        #expect(await eventually { access.open(custom) == 0 && access.open(other) == 1 })

        store.resetFolder()
        #expect(await eventually { access.isBalanced })
    }

    @Test func aDriveThatIsEjectedAndComesBackIsOpenedAgain() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let access = sandbox.system.folderAccess
        let (store, custom) = try start(sandbox, client: ScriptedService())
        sandbox.system.workspace.post(
            name: NSWorkspace.didUnmountNotification, object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: custom.deletingLastPathComponent()])
        #expect(store.folderWarning != nil)
        #expect(await eventually { access.isBalanced })

        sandbox.system.post(NSWorkspace.didMountNotification)
        #expect(store.folderWarning == nil && access.open(custom) == 1)
        store.resetFolder()
        #expect(await eventually { access.isBalanced })
    }

    @Test func aFolderStaysReadableWhileAnImageFromItIsBeingSet() async throws {
        let sandbox = TestSandbox(defaults: ["perDisplay": true])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let access = sandbox.system.folderAccess
        let service = ControlledService(feed: [sample("a", day: "2026-12-10"), sample("b")])
        defer { service.releaseAll() }
        let (store, custom) = try start(sandbox, client: service)
        let applying = Task { await store.applyNewest() }
        service.release(1)
        try #require(await eventually { service.started == 2 })
        store.resetFolder()
        for _ in 0..<50 { await Task.yield() }
        #expect(access.open(custom) == 1, "the first image comes from it")

        service.release(2)
        #expect(await applying.value)
        #expect(await eventually { access.isBalanced })
    }

    @Test func quittingEndsTheAccess() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let access = sandbox.system.folderAccess
        var (store, custom): (WallpaperStore?, URL) = try start(sandbox, client: ScriptedService())
        await store?.waitForLibrary()
        store?.stop()
        await store?.images.finishWrites()
        #expect(access.open(custom) == 1, "pending writes may still need it")
        store = nil
        #expect(await eventually { access.isBalanced })
    }
}
