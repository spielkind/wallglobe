import Foundation

/// Coordinates access to canonical paths. `ImageRepository` decides which files are eligible for cleanup.
final class FileActivity {
    private var reservations: [String: Int] = [:]
    private var writers: [String: Task<Bool, Error>] = [:]
    private var deletion: Task<Set<String>, Never>?
    private var publishedSinceScan: Set<String> = []
    private var closed = false

    var hasPendingWrites: Bool { !writers.isEmpty }
    var isDeleting: Bool { deletion != nil }

    /// No suspension between waiting out a deletion and protecting every path used by the lookup.
    func withReservation<Value>(_ files: [URL], _ read: @MainActor () async -> Value) async -> Value {
        await waitForDeletion()
        let paths = files.map(Desktop.canonicalPath)
        paths.forEach(reserve)
        defer { paths.forEach(release) }
        return await read()
    }

    /// Keeps cleanup from deleting the file until it is released as often as it was reserved.
    func reserve(_ path: String) { reservations[path, default: 0] += 1 }

    func release(_ path: String) {
        reservations[path, default: 0] -= 1
        if reservations[path] == 0 { reservations[path] = nil }
    }

    /// Register before waiting. A second writer shares the first result, including a failure.
    func write(_ file: URL, _ publish: @escaping @MainActor (String) async throws -> Bool) async throws -> Bool {
        let path = Desktop.canonicalPath(file)
        if let writer = writers[path] { return try await writer.value }
        guard !closed else { throw CancellationError() }
        let writer = Task {
            await waitForDeletion()
            return try await publish(path)
        }
        writers[path] = writer
        defer { writers[path] = nil }
        return try await writer.value
    }

    /// Reject new work, but never cancel the final identity update of a copy.
    func close() {
        closed = true
        deletion?.cancel()
    }

    func finishWrites() async {
        close()
        for writer in writers.values { _ = try? await writer.value }
    }

    func beginScan() { publishedSinceScan.removeAll() }
    func published(_ path: String) { publishedSinceScan.insert(path) }

    func canDropRecord(_ path: String) -> Bool {
        writers[path] == nil && !publishedSinceScan.contains(path)
    }

    /// A storage estimate uses its own snapshot, not the last cleanup scan.
    func canRemove(_ path: String, preview: Bool = false) -> Bool {
        reservations[path] == nil && (preview ? writers[path] == nil : canDropRecord(path))
    }

    func withDeletion(_ remove: @escaping @MainActor () async -> Set<String>) async -> Set<String> {
        await waitForDeletion()
        guard !closed, !Task.isCancelled else { return [] }
        let task = Task { await remove() }
        deletion = task
        defer { if deletion == task { deletion = nil } }
        return await task.value
    }

    private func waitForDeletion() async {
        while let task = deletion {
            FileTestSeams.waitingForDeletion?()
            _ = await task.value
            if deletion == task { break }
        }
    }
}
