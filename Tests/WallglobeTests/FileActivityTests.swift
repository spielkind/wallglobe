import Foundation
import Testing

@testable import Wallglobe

@Suite @MainActor struct FileActivityTests {
    private let image = URL(filePath: "/tmp/preview.jpg")
    private let alias = URL(filePath: "/private/tmp/preview.jpg")

    @Test func aReservationLastsThroughTheLastLookupOfTheSamePath() async {
        let files = FileActivity(), path = Desktop.canonicalPath(image)
        await files.withReservation([image]) {
            await files.withReservation([alias]) {
                #expect(!files.canRemove(path, preview: true))
            }
            #expect(!files.canRemove(path))
        }
        #expect(files.canRemove(path))
    }

    @Test func aWriterCanBeJoinedDuringShutdownButNotRestarted() async throws {
        let files = FileActivity(), gate = Gate()
        defer { gate.open() }
        let first = Task {
            try await files.write(image) { path in
                await gate.wait()
                files.published(path)
                return true
            }
        }
        try #require(await eventually { gate.isWaiting })
        let path = Desktop.canonicalPath(alias)
        #expect(!files.canDropRecord(path) && !files.canRemove(path, preview: true))
        files.close()
        Task { gate.open() }
        let joined = try await files.write(alias) { _ in false }
        #expect(joined)
        #expect(try await first.value)
        #expect(!files.canDropRecord(path) && !files.canRemove(path))
        #expect(files.canRemove(path, preview: true))
        files.beginScan()
        #expect(files.canDropRecord(path) && files.canRemove(path))
        await #expect(throws: CancellationError.self) {
            try await files.write(image) { _ in true }
        }
        let removed = await files.withDeletion(of: [path]) { [path] }
        #expect(removed.isEmpty)
    }

    @Test func aCancelledDeletionStillHoldsReadersAndWritersUntilItEnds() async throws {
        let files = FileActivity(), gate = Gate()
        defer { gate.open() }
        let deletion = Task {
            await files.withDeletion(of: [Desktop.canonicalPath(image)]) {
                await gate.wait()
                return Task.isCancelled ? [] : ["removed"]
            }
        }
        try #require(await eventually { gate.isWaiting })
        let readerWaiting = Flag(), writerWaiting = Flag()
        var read = false, wrote = false
        let reader = Task {
            await FileTestSeams.$waitingForDeletion.withValue({ readerWaiting.set() }) {
                await files.withReservation([image]) { read = true }
            }
        }
        let writer = Task {
            try await FileTestSeams.$waitingForDeletion.withValue({ writerWaiting.set() }) {
                try await files.write(image) { _ in
                    wrote = true
                    return true
                }
            }
        }
        try #require(await eventually { readerWaiting.isSet && writerWaiting.isSet })
        files.close()
        #expect(files.isDeleting && files.hasPendingWrites && !read && !wrote)
        gate.open()
        await files.finishWrites()
        #expect(wrote)
        await reader.value
        #expect(try await writer.value)
        #expect(await deletion.value.isEmpty)
        #expect(read && !files.isDeleting && !files.hasPendingWrites && files.isIdle)
    }

    /// A deletion on a drive that stopped responding: other files are still read and written.
    @Test func aHangingDeletionOnlyHoldsItsOwnFiles() async throws {
        let files = FileActivity(), gate = Gate()
        defer { gate.open() }
        let deletion = Task {
            await files.withDeletion(of: ["/Volumes/Share/old.jpg"]) {
                await gate.wait()
                return []
            }
        }
        try #require(await eventually { gate.isWaiting })
        #expect(await files.withReservation([image]) { true })
        #expect(try await files.write(image) { _ in true })
        #expect(files.isDeleting)
        gate.open()
        _ = await deletion.value
    }

    @Test func aHangingWriterDoesntKeepTheAppFromQuitting() async throws {
        let files = FileActivity(), gate = Gate()
        defer { gate.open() }
        let writer = Task {
            try await files.write(image) { _ in
                await gate.wait()
                return true
            }
        }
        try #require(await eventually { gate.isWaiting })
        await files.finishWrites(within: .milliseconds(50))
        #expect(files.hasPendingWrites, "given up on")
        gate.open()
        #expect(try await writer.value)
    }
}
