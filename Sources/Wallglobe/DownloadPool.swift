import Foundation

/// One in-flight transfer per image and requested size. Only the caller knows how to fetch and publish it.
final class DownloadPool {
    enum Use { case user, preview, automatic }

    private struct Key: Hashable {
        let id: String
        let uhd: Bool
    }

    private struct Transfer {
        let task: Task<URL?, Never>
        let automatic: Bool
        let handoff: Handoff
        var pinned: Bool
        var previews = 0
    }

    /// Waiters keep this link even if the replacement finishes and leaves the pool first.
    private final class Handoff {
        var successor: Transfer?
    }

    private var running: [Key: Transfer] = [:]

    func file(for id: String, uhd: Bool, use: Use, fetch: @escaping @MainActor () async -> URL?) async -> URL? {
        let key = Key(id: id, uhd: uhd)
        var transfer = join(key, use: use, fetch: fetch)
        while true {
            let task = transfer.task, handoff = transfer.handoff
            let file: URL?
            if use == .preview {
                file = await withTaskCancellationHandler {
                    await task.value
                } onCancel: {
                    Task { @MainActor in self.previewLeft(key, handoff) }
                }
            } else {
                file = await task.value
            }
            if let file { return file }
            guard !Task.isCancelled, let successor = handoff.successor else { return nil }
            FileTestSeams.followingReplacement?()
            transfer = successor
        }
    }

    private func join(_ key: Key, use: Use, fetch: @escaping @MainActor () async -> URL?) -> Transfer {
        var transfer: Transfer
        if let current = running[key], !current.task.isCancelled, use == .automatic || !current.automatic {
            transfer = current
        } else {
            // A foreground request may use networks that a background transfer cannot.
            let replaced = running.removeValue(forKey: key)
            replaced?.task.cancel()
            let handoff = Handoff()
            let task = Task {
                defer { if running[key]?.handoff === handoff { running[key] = nil } }
                return await fetch()
            }
            transfer = Transfer(task: task, automatic: use == .automatic, handoff: handoff, pinned: replaced?.pinned == true)
            replaced?.handoff.successor = transfer
        }
        if use == .preview { transfer.previews += 1 } else { transfer.pinned = true }
        running[key] = transfer
        return transfer
    }

    private func previewLeft(_ key: Key, _ handoff: Handoff) {
        guard var transfer = running[key], transfer.handoff === handoff else { return }
        transfer.previews -= 1
        if transfer.previews == 0, !transfer.pinned {
            running[key] = nil
            transfer.task.cancel()
        } else {
            running[key] = transfer
        }
    }

    func cancel(automaticOnly: Bool = false) {
        for (key, transfer) in running where !automaticOnly || transfer.automatic {
            running[key] = nil
            transfer.task.cancel()
        }
    }
}
