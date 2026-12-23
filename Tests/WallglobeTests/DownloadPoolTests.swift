import Foundation
import Testing

@testable import Wallglobe

@Suite @MainActor struct DownloadPoolTests {
    @Test func aCancelledCallerLeavesImmediatelyWithoutStoppingTheOtherWaiter() async throws {
        let pool = DownloadPool<URL>(), gate = Gate()
        defer { gate.open() }
        let file = URL(filePath: "/shared")
        var left = false, joined = false
        let first = Task {
            defer { left = true }
            return await pool.file(for: "image", uhd: true, use: .user) {
                await gate.wait()
                return Task.isCancelled ? nil : file
            }
        }
        try #require(await eventually { gate.isWaiting })
        let second = Task {
            joined = true
            return await pool.file(for: "image", uhd: true, use: .preview) { nil }
        }
        try #require(await eventually { joined })
        first.cancel()
        try #require(await eventually { left })
        #expect(await first.value == nil)
        gate.open()
        #expect(await second.value == file)
    }

    @Test func onlyMatchingImagesAndSizesJoinAnActiveTransfer() async throws {
        let pool = DownloadPool<URL>(), gate = Gate()
        defer { gate.open() }
        let uhd = URL(filePath: "/a-uhd"), hd = URL(filePath: "/a-hd"), other = URL(filePath: "/b-uhd")
        let first = Task {
            await pool.file(for: "a", uhd: true, use: .user) {
                await gate.wait()
                return uhd
            }
        }
        try #require(await eventually { gate.isWaiting })
        var independent: [URL?] = []
        let separate = Task {
            independent.append(await pool.file(for: "a", uhd: false, use: .user) { hd })
            independent.append(await pool.file(for: "b", uhd: true, use: .user) { other })
        }
        try #require(await eventually { independent.count == 2 })
        await separate.value
        #expect(independent == [hd, other])
        // The next turn on the main actor is after the second caller has joined.
        Task { gate.open() }
        let joined = await pool.file(for: "a", uhd: true, use: .automatic) { nil }
        #expect(joined == uhd)
        #expect(await first.value == uhd)
        #expect(await pool.file(for: "a", uhd: true, use: .user) { nil } == nil, "completed transfers are not cached")
    }

    @Test func theReplacementDoesNotWaitForTheCancelledWorker() async throws {
        let pool = DownloadPool<URL>(), gate = Gate()
        defer { gate.open() }
        let expected = URL(filePath: "/user")
        var oldFinished = false, returned = false
        let background = Task {
            defer { returned = true }
            return await pool.file(for: "a", uhd: true, use: .automatic) {
                await gate.wait()
                #expect(Task.isCancelled)
                oldFinished = true
                return nil
            }
        }
        try #require(await eventually { gate.isWaiting })
        var replacement: URL?
        let user = Task { replacement = await pool.file(for: "a", uhd: true, use: .user) { expected } }
        try #require(await eventually { replacement == expected && returned })
        await user.value
        gate.open()
        #expect(await background.value == expected)
        #expect(await eventually { oldFinished })
    }

    @Test func sleepDropsBackgroundWorkWithoutCancellingTheForeground() async throws {
        let pool = DownloadPool<URL>(), background = Gate(), foreground = Gate()
        defer { background.open(); foreground.open() }
        let file = URL(filePath: "/image")
        let automatic = Task {
            await pool.file(for: "a", uhd: true, use: .automatic) {
                await background.wait()
                return Task.isCancelled ? nil : file
            }
        }
        let user = Task {
            await pool.file(for: "b", uhd: true, use: .user) {
                await foreground.wait()
                return Task.isCancelled ? nil : file
            }
        }
        try #require(await eventually { background.isWaiting && foreground.isWaiting })
        pool.cancel(automaticOnly: true)
        Task { background.open() }
        let next = await pool.file(for: "a", uhd: true, use: .user) { file }
        #expect(next == file)
        foreground.open()
        #expect(await automatic.value == nil)
        #expect(await user.value == file)
    }
}
