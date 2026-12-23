import CoreGraphics
import Foundation

/// Orders wallpaper requests. The store still owns the actual downloads and desktop changes.
struct ApplyArbiter {
    enum Target: Hashable {
        case allScreens
        case screen(CGDirectDisplayID)
    }

    enum Reason {
        case user, daily, rotation
        var automatic: Bool { self != .user }
    }

    final class Request {
        let target: Target
        let reason: Reason
        fileprivate let generation: Int
        fileprivate var cancelWait: (() -> Void)?

        fileprivate init(target: Target, reason: Reason, generation: Int) {
            self.target = target
            self.reason = reason
            self.generation = generation
        }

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

    private var active: [Target: Request] = [:]

    var userIsChoosing: Bool { active.values.contains { $0.reason == .user } }

    mutating func rotationSettingsChanged() {
        if active[.allScreens]?.reason == .rotation { discard(.allScreens) }
    }

    mutating func cancelAutomatic() {
        if active[.allScreens]?.reason.automatic == true { discard(.allScreens) }
    }

    mutating func cancelDaily() {
        if active[.allScreens]?.reason == .daily { discard(.allScreens) }
    }

    /// Claim the target before waiting for the feed, a folder listing or a download.
    mutating func begin(_ target: Target, reason: Reason, generation: Int) -> Request {
        let request = Request(target: target, reason: reason, generation: generation)
        if request.target == .allScreens {
            discardAll()
        } else {
            discard(.allScreens)
            discard(request.target)
        }
        active[request.target] = request
        return request
    }

    /// Automatic requests are discarded as soon as their reason ends (sleep, another feed, the setting switched off);
    /// a choice of the user only pauses while another user is active.
    func isCurrent(_ request: Request, session: DesktopSession) -> Bool {
        session != .inactive && active[request.target] === request
    }

    /// Called only when at least one display changed. Only a successful manual pick for all displays
    /// in the current feed can stand in for the daily image.
    func standsInForDaily(_ request: Request, generation: Int, mainSucceeded: Bool) -> Bool {
        request.reason == .user && request.target == .allScreens && request.generation == generation && mainSucceeded
    }

    mutating func finish(_ request: Request) {
        if active[request.target] === request { active[request.target] = nil }
    }

    mutating func invalidateAll() {
        discardAll()
    }

    private mutating func discard(_ target: Target) {
        active.removeValue(forKey: target)?.cancelWait?()
    }

    private mutating func discardAll() {
        for request in active.values { request.cancelWait?() }
        active.removeAll()
    }
}
