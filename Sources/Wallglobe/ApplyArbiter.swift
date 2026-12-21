import CoreGraphics

/// Orders wallpaper requests. The store still owns the actual downloads and desktop changes.
struct ApplyArbiter {
    enum Target: Equatable {
        case allScreens
        case screen(CGDirectDisplayID)
    }

    enum Reason {
        case user, daily, rotation, folderMove
        var automatic: Bool { self == .daily || self == .rotation }
    }

    struct Request {
        let target: Target
        let reason: Reason
        fileprivate let sequence: Int
        fileprivate let generation: Int
        fileprivate let rotationRevision: Int

        /// Folder moves are serialized, even when they have to move screens individually.
        fileprivate var single: CGDirectDisplayID? {
            if case .screen(let number) = target, reason != .folderMove { return number }
            return nil
        }
    }

    struct Checkpoint {
        fileprivate var sequence = 0
        fileprivate var changesExcludingMoves = 0
        fileprivate var rotationRevision = 0
    }

    private(set) var checkpoint = Checkpoint()
    private(set) var lastSuccessfulPick = 0
    private var displayPicks: [CGDirectDisplayID: Int] = [:]
    private var userChoices = 0

    var userIsChoosing: Bool { userChoices > 0 }

    mutating func rotationSettingsChanged() { checkpoint.rotationRevision += 1 }

    func canReapply(since start: Checkpoint) -> Bool { checkpoint.sequence == start.sequence }

    func canRotate(since start: Checkpoint) -> Bool {
        !userIsChoosing && checkpoint.sequence == start.sequence && checkpoint.rotationRevision == start.rotationRevision
    }

    /// An apply already underway when the folder changed can still win by changing the desktop.
    func canMoveWallpapers(since start: Checkpoint) -> Bool {
        !userIsChoosing && checkpoint.sequence == start.sequence && checkpoint.changesExcludingMoves == start.changesExcludingMoves
    }

    func allowsDaily(applyNewestAfter: Int?, pending: Bool) -> Bool {
        !userIsChoosing && (applyNewestAfter == lastSuccessfulPick || pending)
    }

    /// Claim the target before waiting for the feed, a folder listing or a download.
    mutating func begin(_ target: Target, reason: Reason, generation: Int) -> Request {
        checkpoint.sequence += 1
        let request = Request(
            target: target, reason: reason, sequence: checkpoint.sequence, generation: generation,
            rotationRevision: checkpoint.rotationRevision)
        if reason == .user { userChoices += 1 }
        if let single = request.single {
            displayPicks[single] = request.sequence
        } else {
            displayPicks.removeAll()
        }
        return request
    }

    func isCurrent(_ request: Request, generation: Int, session: DesktopSession, autoChange: Bool, rotationEnabled: Bool) -> Bool {
        guard session != .inactive else { return false }
        switch request.reason {
        case .user, .folderMove: break
        case .daily:
            guard session == .active, autoChange, request.generation == generation else { return false }
        case .rotation:
            guard session == .active, rotationEnabled, request.generation == generation,
                request.rotationRevision == checkpoint.rotationRevision
            else { return false }
        }
        if let single = request.single { return displayPicks[single] == request.sequence }
        return checkpoint.sequence == request.sequence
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
        if let single = request.single, displayPicks[single] == request.sequence { displayPicks[single] = nil }
        if request.reason == .user { userChoices -= 1 }
    }

    mutating func invalidateAll() {
        checkpoint.sequence += 1
        displayPicks.removeAll()
    }
}
