import Foundation

/// Coordinates access to canonical paths. `ImageRepository` decides which files are eligible for cleanup.
final class FileActivity {
    private var reservations: [String: Int] = [:]
    private var writers: [String: Task<Bool, Error>] = [:]
    private var deletion: (paths: Set<String>, task: Task<Set<String>, Never>)?
    private var publishedSinceScan: Set<String> = []
    private var closed = false

    var hasPendingWrites: Bool { !writers.isEmpty }
    var isDeleting: Bool { deletion != nil }
    /// Nothing is read, handed out, written or deleted (tests look for files that are never let go).
    var isIdle: Bool { reservations.isEmpty && writers.isEmpty && deletion == nil }

    /// No suspension between waiting out a deletion and protecting every path used by the lookup.
    func withReservation<Value>(_ files: [URL], _ read: @MainActor () async -> Value) async -> Value {
        let paths = files.map(Desktop.canonicalPath)
        await waitForDeletion(of: Set(paths))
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
            await waitForDeletion(of: [path])
            return try await publish(path)
        }
        writers[path] = writer
        defer { writers[path] = nil }
        return try await writer.value
    }

    /// Reject new work, but never cancel the final identity update of a copy.
    func close() {
        closed = true
        deletion?.task.cancel()
    }

    /// Not without limit: a drive that stopped responding must not keep the app from quitting. What is left behind then
    /// is the same as after a crash.
    func finishWrites(within limit: Duration = .seconds(10)) async {
        close()
        let deadline = ContinuousClock.now + limit
        while hasPendingWrites, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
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

    /// One at a time. Only who needs one of these `paths` waits for it: the drive may stop responding.
    func withDeletion(of paths: Set<String>, _ remove: @escaping @MainActor () async -> Set<String>) async -> Set<String> {
        await waitForDeletion(of: nil)
        guard !closed, !Task.isCancelled else { return [] }
        let task = Task { await remove() }
        deletion = (paths, task)
        defer { if deletion?.task == task { deletion = nil } }
        return await task.value
    }

    /// `nil`: of any files.
    private func waitForDeletion(of paths: Set<String>?) async {
        while let (deleting, task) = deletion, paths?.isDisjoint(with: deleting) != true {
            FileTestSeams.waitingForDeletion?()
            _ = await task.value
            if deletion?.task == task { break }
        }
    }
}
