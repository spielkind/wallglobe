import Foundation

enum DownloadUse { case user, preview, automatic }

/// One in-flight transfer per image and requested size. Only the caller knows how to fetch and publish it.
final class DownloadPool<File: Sendable> {
    private enum Key: Hashable {
        case hd(String), uhd(String)
    }

    private struct Transfer {
        let id: UUID
        let task: Task<Void, Never>
        let automatic: Bool
        var waiters: [UUID: CheckedContinuation<File?, Never>]

        func finish(with file: File?) {
            for waiter in waiters.values { waiter.resume(returning: file) }
        }
    }

    private var running: [Key: Transfer] = [:]

    func file(for id: String, uhd: Bool, use: DownloadUse, fetch: @escaping @MainActor () async -> File?) async -> File? {
        let key: Key = uhd ? .uhd(id) : .hd(id)
        let ticket = UUID()
        let file: File? = await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                guard !Task.isCancelled else { return waiter.resume(returning: nil) }
                if let current = running[key], use == .automatic || !current.automatic {
                    running[key]?.waiters[ticket] = waiter
                    return
                }
                // A foreground transfer may use networks the background one cannot. Move the
                // waiters now: the cancelled worker may finish much later than its replacement.
                let replaced = running.removeValue(forKey: key)
                replaced?.task.cancel()
                let task = Task {
                    let result = await fetch()
                    guard running[key]?.id == ticket else { return }
                    running.removeValue(forKey: key)?.finish(with: result)
                }
                var waiters = replaced?.waiters ?? [:]
                waiters[ticket] = waiter
                running[key] = Transfer(id: ticket, task: task, automatic: use == .automatic, waiters: waiters)
            }
        } onCancel: {
            Task { @MainActor in self.withdraw(ticket, from: key) }
        }
        return Task.isCancelled ? nil : file
    }

    private func withdraw(_ ticket: UUID, from key: Key) {
        guard let waiter = running[key]?.waiters.removeValue(forKey: ticket) else { return }
        if running[key]?.waiters.isEmpty == true {
            running.removeValue(forKey: key)?.task.cancel()
        }
        waiter.resume(returning: nil)
    }

    func cancel(automaticOnly: Bool = false) {
        for (key, transfer) in running where !automaticOnly || transfer.automatic {
            running[key] = nil
            transfer.task.cancel()
            transfer.finish(with: nil)
        }
    }
}
