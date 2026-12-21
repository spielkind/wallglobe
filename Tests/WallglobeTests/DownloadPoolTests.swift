import Foundation
import Testing

@testable import Wallglobe

@Suite @MainActor struct DownloadPoolTests {
    @Test func onlyMatchingImagesAndSizesJoinAnActiveTransfer() async throws {
        let pool = DownloadPool(), gate = Gate()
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

    @Test func aSlowWaiterCanFollowAnAlreadyFinishedReplacement() async throws {
        let pool = DownloadPool(), gate = Gate()
        defer { gate.open() }
        let expected = URL(filePath: "/user")
        let background = Task {
            await pool.file(for: "a", uhd: true, use: .automatic) {
                await gate.wait()
                #expect(Task.isCancelled)
                return nil
            }
        }
        try #require(await eventually { gate.isWaiting })
        var replacement: URL?
        let user = Task { replacement = await pool.file(for: "a", uhd: true, use: .user) { expected } }
        try #require(await eventually { replacement == expected })
        await user.value
        gate.open()
        #expect(await background.value == expected)
    }

    @Test func sleepDropsBackgroundWorkWithoutCancellingTheForeground() async throws {
        let pool = DownloadPool(), background = Gate(), foreground = Gate()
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
