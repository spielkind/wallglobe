import Foundation
import Testing

@testable import Wallglobe

@Suite @MainActor struct RetentionTests {
    @Test func oldSettingsAndUnknownFutureValuesAreSafe() {
        for (values, expected): ([String: Any], Retention) in [
            ([:], .always), (["keepArchive": true], .always), (["keepArchive": false], .current),
            (["retention": "unknown"], .always), (["retention": "month"], .month),
            (["retention": "current", "keepArchive": false], .current),
        ] {
            let sandbox = TestSandbox(defaults: values)
            defer { sandbox.remove() }
            let store = sandbox.store()
            #expect(store.retention == expected && sandbox.defaults.object(forKey: "keepArchive") == nil)
            store.retention = .quarter
            #expect(sandbox.store().retention == .quarter && sandbox.defaults.object(forKey: "keepArchive") == nil)
        }
    }

    @Test func monthEndUsesTheLocalCalendarDayAndKeepsTheBoundary() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2024-03-31T23:30:00Z"))
        let cutoff = Retention.month.cutoff(at: now, timeZone: .gmt)
        #expect(cutoff == "2024-02-29")
        #expect(Retention.month.cutoff(at: now, timeZone: try #require(TimeZone(secondsFromGMT: 7200))) == "2024-03-01")
        #expect(Retention.quarter.cutoff(at: now, timeZone: .gmt) == "2023-12-31")
        #expect(Retention.year.cutoff(at: now, timeZone: .gmt) == "2023-03-31")
        let last = sample("last", day: "2024-02-28"), boundary = sample("boundary", day: "2024-02-29")
        for name in last.allFileNames { #expect(Retention.month.permits(name, before: cutoff)) }
        for name in boundary.allFileNames { #expect(!Retention.month.permits(name, before: cutoff)) }
        #expect(!Retention.month.permits("2024-02-31_bing_a-12345678_hd.jpg", before: "2025-01-01"))
    }

    @Test func estimatesUseOnlyRecordedFilesAndRecheckProtectionBeforeDeletion() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let old = sample("old", day: "2001-01-01"), older = sample("older", day: "2000-02-01")
        let current = sample("new", day: Wallpaper.dayFormat.string(from: .now))
        // A smaller JPEG in the UHD slot would trigger a second, upgraded copy when favorited.
        let data = try testJPEG(width: 3840, height: 2160)
        let store = sandbox.store(image: data)
        for w in [old, older, current] { try #require(await store.ensureDownloaded(w) != nil) }
        try sandbox.download(sample("foreign", day: "2002-01-01"))
        let preview = await store.storagePreview(for: .month)
        #expect(preview.canEvaluate && preview.count == 3 && preview.removableCount == 2)
        #expect(preview.bytes == Int64(data.count * 3) && preview.removableBytes == Int64(data.count * 2))
        #expect(store.retention == .always && !Desktop.isMissing(sandbox.file(older)))
        try #require(await store.addFavorite(old))
        store.retention = .month
        await store.cleanUpAndWait()
        #expect(Desktop.isMissing(sandbox.file(older)) && !Desktop.isMissing(sandbox.file(old)))
        #expect(!Desktop.isMissing(sandbox.file(current)))
        let after = await store.storagePreview(for: .month)
        #expect(after.count == 2)
        #expect(after.removableCount == 0)
    }

    @Test func previewNeverMovesOrRepairsAList() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        let file = store.library.directory.appending(path: "bing-fr-FR.json")
        try FileManager.default.createDirectory(at: store.library.directory, withIntermediateDirectories: true)
        let broken = Data("[1,".utf8)
        try broken.write(to: file)
        let preview = await store.storagePreview(for: .current)
        #expect(!preview.canEvaluate && preview.removableCount == 0)
        #expect(try Data(contentsOf: file) == broken)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.library.directory.path) == ["bing-fr-FR.json"])
    }

    @Test func aChangedSetOfCandidatesNeedsAnotherConfirmation() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        let before = await store.storagePreview(for: .current)
        let added = try #require(await store.ensureDownloaded(sample("added")))
        let revised = try #require(await store.confirmRetention(before))
        #expect(revised.removableCount == 1 && store.retention == .always && !Desktop.isMissing(added))
        #expect(await store.confirmRetention(revised) == nil)
        #expect(await eventually { Desktop.isMissing(added) })
    }

    @Test(arguments: [true, false])
    func cleanupRechecksTheDesktopAndHistoryAfterQueuing(protectByHistory: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let image = sample("protected")
        let store = sandbox.store(feed: [image])
        let file = try #require(await store.ensureDownloaded(image))
        let gate = Gate()
        defer { gate.open() }
        let cleanup = Task {
            await FileTestSeams.$beforeDeleting.withValue({ await gate.wait() }) {
                store.retention = .current
                await store.cleanUpAndWait()
            }
        }
        try #require(await eventually { gate.isWaiting })
        if protectByHistory {
            await store.refreshAndWait(force: true)
        } else {
            sandbox.desktop.images["display-0"] = file
        }
        gate.open()
        await cleanup.value
        #expect(!Desktop.isMissing(file) && store.ownedFiles.files[Desktop.canonicalPath(file)] != nil)
    }

    /// Only the archive knows the image, and the other display's is still downloading: nothing but the running
    /// apply protects its file.
    @Test func cleanupKeepsTheFileOfAnImageThatIsBeingSet() async throws {
        let sandbox = TestSandbox(defaults: ["perDisplay": true])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let image = sample("archived", day: "2001-01-01"), missing = sample("missing", day: Wallpaper.dayFormat.string(from: .now))
        let service = ControlledService(feed: [])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        await store.waitForLibrary()
        service.release(1)
        service.release(2)
        let file = try #require(await store.ensureDownloaded(image))
        let unused = try #require(await store.ensureDownloaded(sample("unused", day: "2001-01-02")))
        store.library.archive = [missing, image]
        let applying = Task { await store.applyRandom() }
        try #require(await eventually { service.started == 3 })
        store.retention = .current
        await store.cleanUpAndWait()
        #expect(!Desktop.isMissing(file))

        service.release(3)
        #expect(await applying.value)
        await store.cleanUpAndWait()
        #expect(Set(sandbox.desktop.shown) == [file.lastPathComponent, missing.fileName(uhd: true)] && !Desktop.isMissing(file))
        #expect(Desktop.isMissing(unused), "the cleanup after it did run")
    }

    /// Like a network share: images work, and nothing there is ever deleted.
    @Test func withoutAVolumeUUIDImagesAreUsedButNeverDeleted() async throws {
        try await FileTestSeams.$withoutVolumeUUID.withValue(true) {
            try await FileTestSeams.$withoutExclusiveRename.withValue(true) {
                let sandbox = TestSandbox(defaults: ["dimInDarkMode": true])
                defer { sandbox.remove() }
                let a = sample("a")
                let store = sandbox.store(feed: [a], image: try testJPEG())
                #expect(await store.applyNewest())
                #expect(sandbox.desktop.shown == [Desktop.dimmedName(a.fileName(uhd: true))])
                let old = try #require(await store.ensureDownloaded(sample("old", day: "2001-01-01")))
                let record = store.ownedFiles.files
                store.retention = .current
                await store.cleanUpAndWait()
                #expect(!Desktop.isMissing(old) && store.ownedFiles.files == record)
                #expect(await eventually { store.images.isIdle })
            }
        }
    }

    @Test func aHistoryUpdatedAndSwitchedAwayDuringAScanStillProtectsItsImages() async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        let image = sample("returned")
        let service = ScriptedService(feed: [image])
        service.setFeed([sample("other")], market: "en-US")
        let store = sandbox.store(client: service)
        await store.waitForLibrary()
        let file = try #require(await store.ensureDownloaded(image))
        let gate = Gate()
        defer { gate.open() }
        let cleanup = Task {
            await FileTestSeams.$afterCleanupScan.withValue({ await gate.wait() }) {
                store.retention = .current
                await store.cleanUpAndWait()
            }
        }
        try #require(await eventually { gate.isWaiting })
        await store.refreshAndWait(force: true)
        store.market = "en-US"
        await store.refreshAndWait()
        try #require(store.current?.name == "other")
        gate.open()
        await cleanup.value
        #expect(!Desktop.isMissing(file))
    }

    @Test func aPartialHistoryProtectsItsImageWithoutWritingACopyOnPreview() async throws {
        let sandbox = TestSandbox(defaults: ["market": "en-US"])
        defer { sandbox.remove() }
        let store = sandbox.store()
        let image = sample("partial")
        _ = try #require(await store.ensureDownloaded(image))
        _ = try #require(await store.ensureDownloaded(sample("another")))
        let file = store.library.directory.appending(path: "bing-fr-FR.json")
        let broken = Data("[{\"id\":\"\(image.id)\"}]".utf8)
        try broken.write(to: file)
        let preview = await store.storagePreview(for: .current)
        #expect(preview.canEvaluate && preview.removableCount == 1)
        #expect(preview.candidates[Desktop.canonicalPath(sandbox.file(image))] == nil)
        #expect(try Data(contentsOf: file) == broken)
        let files = try FileManager.default.contentsOfDirectory(atPath: store.library.directory.path)
        #expect(!files.contains { $0.contains(".broken-") })
    }

    @Test(arguments: [true, false])
    func retryCanReadRestoredFavoritesWithoutChangingThem(partial: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let file = sandbox.library.directory.appending(path: Library.favoritesName)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let store = sandbox.store()
        #expect(await !store.storagePreview(for: .month).canEvaluate)
        try FileManager.default.removeItem(at: file)
        var data = try JSONEncoder().encode([sample("restored")])
        if partial {
            data.removeLast()
            data.append(Data(",42]".utf8))
            try data.write(to: sandbox.library.directory.appending(path: "favorites.json.broken-1"))
        }
        try data.write(to: file)
        await store.retryStorageReads()
        #expect(await store.storagePreview(for: .month).canEvaluate)
        #expect(store.isFavorite(sample("restored")))
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func retryingOwnershipRefreshesTheSettingsEstimate() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let record = sandbox.library.directory.appending(path: OwnedFiles.fileName)
        try FileManager.default.createDirectory(at: record, withIntermediateDirectories: true)
        let store = sandbox.store()
        await store.waitForLibrary()
        let revision = store.storageRevision
        try FileManager.default.removeItem(at: record)
        try Data("{}".utf8).write(to: record)
        await store.retryStorageReads()
        #expect(store.storageRevision != revision && !store.ownedFiles.isUnreadable)
    }

    @Test func inUseImagesProtectBothDimmedAndOriginalPaths() {
        let a = "/tmp/2026-01-01_bing_A-12345678_hd.jpg", b = "/tmp/2026-01-02_bing_B-12345678_hd_dim.heic"
        let keep = Plan.protectedPaths([a, b])
        #expect(keep == ["/private" + a, "/private" + Desktop.dimmedName(a), "/private" + b, "/private" + Desktop.undimmedName(b)])
    }

    /// A new source must not be forgotten in one of these patterns: its images would lose their protection.
    @Test(arguments: Source.allCases)
    func theFilesOfEverySourceAreRecognized(_ source: Source) {
        let name = "2026-12-09_\(source.rawValue)_a-1a2b3c4d_uhd.jpg"
        #expect(Desktop.isOwnFileName(name) && Desktop.isOwnFileName("2026-12-09_\(source.rawValue)_a.jpg", includingLegacy: true))
        #expect(!Desktop.isOwnFileName(name.replacing(source.rawValue, with: "holiday")))
        #expect(Library.isHistoryFile("\(source.rawValue)-de-DE.json") && !Library.isHistoryFile("holiday-de-DE.json"))
        #expect(Library.protectedHashes(in: Data(name.utf8)) == ["1a2b3c4d"])
    }
}
