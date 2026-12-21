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
            try await files.write(image, allowNew: true) { path in
                await gate.wait()
                files.published(path)
                return true
            }
        }
        try #require(await eventually { gate.isWaiting })
        let path = Desktop.canonicalPath(alias)
        #expect(!files.canDropRecord(path) && !files.canRemove(path, preview: true))
        Task { gate.open() }
        let joined = try await files.write(alias, allowNew: false) { _ in false }
        #expect(joined)
        #expect(try await first.value)
        #expect(!files.canDropRecord(path) && !files.canRemove(path))
        #expect(files.canRemove(path, preview: true))
        files.beginScan()
        #expect(files.canDropRecord(path) && files.canRemove(path))
        await #expect(throws: CancellationError.self) {
            try await files.write(image, allowNew: false) { _ in true }
        }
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
        files.cancelDeletion()
        let readerWaiting = Flag(), writerWaiting = Flag()
        var read = false, wrote = false
        let reader = Task {
            await FileTestSeams.$waitingForDeletion.withValue({ readerWaiting.set() }) {
                await files.withReservation([image]) { read = true }
            }
        }
        let writer = Task {
            try await FileTestSeams.$waitingForDeletion.withValue({ writerWaiting.set() }) {
                try await files.write(image, allowNew: true) { _ in
                    wrote = true
                    return true
                }
            }
        }
        try #require(await eventually { readerWaiting.isSet && writerWaiting.isSet })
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
