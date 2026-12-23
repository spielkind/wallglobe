import CoreGraphics
import Foundation

/// Orders wallpaper requests. The store still owns the actual downloads and desktop changes.
struct ApplyArbiter {
    enum Target: Hashable {
        case allScreens
        case screen(CGDirectDisplayID)
    }

    enum Reason {
        case user, daily, rotation, folderMove
        var automatic: Bool { self == .daily || self == .rotation }
    }

    final class Request {
        let target: Target
        let reason: Reason
        fileprivate let sequence: Int
        fileprivate let generation: Int
        fileprivate var cancelWait: (() -> Void)?

        fileprivate init(target: Target, reason: Reason, sequence: Int, generation: Int) {
            self.target = target
            self.reason = reason
            self.sequence = sequence
            self.generation = generation
        }

        /// Folder moves are serialized, even when they have to move screens individually.
        fileprivate var scope: Target { reason == .folderMove ? .allScreens : target }

        /// Cancel this request's wait, not the underlying transfer shared with other callers.
        func waitForFile<File: Sendable>(_ load: @escaping @MainActor () async -> File?) async -> File? {
            let task = Task { await load() }
            cancelWait = { task.cancel() }
            defer { cancelWait = nil }
            return await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        }
    }

    struct Checkpoint {
        fileprivate var sequence = 0
        fileprivate var changesExcludingMoves = 0
        fileprivate var rotationRevision = 0
    }

    private(set) var checkpoint = Checkpoint()
    private(set) var lastSuccessfulPick = 0
    private var active: [Target: Request] = [:]

    var userIsChoosing: Bool { active.values.contains { $0.reason == .user } }

    mutating func rotationSettingsChanged() {
        checkpoint.rotationRevision += 1
        if active[.allScreens]?.reason == .rotation { discard(.allScreens) }
    }

    mutating func cancelAutomatic() {
        if active[.allScreens]?.reason.automatic == true { discard(.allScreens) }
    }

    mutating func cancelDaily() {
        if active[.allScreens]?.reason == .daily { discard(.allScreens) }
    }

    func canReapply(since start: Checkpoint) -> Bool { checkpoint.sequence == start.sequence }

    func canRotate(since start: Checkpoint) -> Bool {
        !userIsChoosing && checkpoint.sequence == start.sequence && checkpoint.rotationRevision == start.rotationRevision
    }

    /// An unsuccessful choice leaves the old image to move; only a real desktop change supersedes it.
    func canMoveWallpapers(since start: Checkpoint) -> Bool {
        !userIsChoosing && checkpoint.changesExcludingMoves == start.changesExcludingMoves
    }

    func allowsDaily(applyNewestAfter: Int?, pending: Bool) -> Bool {
        !userIsChoosing && (applyNewestAfter == lastSuccessfulPick || pending)
    }

    /// Claim the target before waiting for the feed, a folder listing or a download.
    mutating func begin(_ target: Target, reason: Reason, generation: Int) -> Request {
        checkpoint.sequence += 1
        let request = Request(target: target, reason: reason, sequence: checkpoint.sequence, generation: generation)
        if request.scope == .allScreens {
            discardAll()
        } else {
            discard(.allScreens)
            discard(request.scope)
        }
        active[request.scope] = request
        return request
    }

    func isCurrent(_ request: Request, generation: Int, session: DesktopSession, autoChange: Bool, rotationEnabled: Bool) -> Bool {
        guard session != .inactive, active[request.scope] === request else { return false }
        switch request.reason {
        case .user, .folderMove: return true
        case .daily: return session == .active && autoChange && request.generation == generation
        case .rotation: return session == .active && rotationEnabled && request.generation == generation
        }
    }

    /// Called only when at least one display changed. Only a successful manual pick for all displays
    /// in the current feed can stand in for the daily image.
    mutating func recordChange(_ request: Request, generation: Int, mainSucceeded: Bool) -> Bool {
        if request.reason != .folderMove { checkpoint.changesExcludingMoves += 1 }
        guard request.reason == .user, request.target == .allScreens, request.generation == generation, mainSucceeded else { return false }
        lastSuccessfulPick = request.sequence
        return true
    }

    mutating func finish(_ request: Request) {
        if active[request.scope] === request { active[request.scope] = nil }
    }

    mutating func invalidateAll() {
        checkpoint.sequence += 1
        discardAll()
    }

    private mutating func discard(_ scope: Target) {
        active.removeValue(forKey: scope)?.cancelWait?()
    }

    private mutating func discardAll() {
        for request in active.values { request.cancelWait?() }
        active.removeAll()
    }
}
