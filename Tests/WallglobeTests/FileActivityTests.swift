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
        let removed = await files.withDeletion { [path] }
        #expect(removed.isEmpty)
    }

    @Test func aCancelledDeletionStillHoldsReadersAndWritersUntilItEnds() async throws {
        let files = FileActivity(), gate = Gate()
        defer { gate.open() }
        let deletion = Task {
            await files.withDeletion {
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
        #expect(read && !files.isDeleting && !files.hasPendingWrites)
    }
}
