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

    enum Session { case active, asleep, inactive }

    struct Request {
        fileprivate let sequence: Int
        fileprivate let target: Target
        fileprivate let reason: Reason
        fileprivate let generation: Int
        fileprivate let rotationRevision: Int

        /// Folder moves are serialized, even when they have to move screens individually.
        fileprivate var single: CGDirectDisplayID? {
            if case .screen(let number) = target, reason != .folderMove { return number }
            return nil
        }
    }

    private(set) var sequence = 0
    private(set) var lastUserApply = 0
    private(set) var lastSuccessfulPick = 0
    private(set) var desktopChanges = 0
    private var displayPicks: [CGDirectDisplayID: Int] = [:]
    private var changesExcludingMoves = 0
    private var rotationRevision = 0
    private var userChoices = 0

    var userIsChoosing: Bool { userChoices > 0 }
    var rotationCheckpoint: (sequence: Int, settings: Int) { (sequence, rotationRevision) }
    /// A request already underway when the folder changed can still win by changing the desktop.
    var folderCheckpoint: (sequence: Int, changes: Int) { (sequence, changesExcludingMoves) }

    mutating func rotationSettingsChanged() { rotationRevision += 1 }

    /// Random and daily shortcuts also have a preparation phase before their first apply.
    mutating func beginUserChoice() { userChoices += 1 }
    mutating func endUserChoice() { userChoices -= 1 }

    func allowsDaily(applyNewestAfter: Int?, pending: Bool) -> Bool {
        !userIsChoosing && (applyNewestAfter == lastSuccessfulPick || pending)
    }

    mutating func begin(_ target: Target, reason: Reason, generation: Int) -> Request {
        sequence += 1
        let request = Request(
            sequence: sequence, target: target, reason: reason, generation: generation, rotationRevision: rotationRevision)
        if reason == .user {
            lastUserApply = sequence
            beginUserChoice()
        }
        if let single = request.single {
            displayPicks[single] = sequence
        } else {
            displayPicks.removeAll()
        }
        return request
    }

    func isCurrent(_ request: Request, generation: Int, session: Session, autoChange: Bool, rotationEnabled: Bool) -> Bool {
        guard session != .inactive else { return false }
        switch request.reason {
        case .user, .folderMove: break
        case .daily:
            guard session == .active, autoChange, request.generation == generation else { return false }
        case .rotation:
            guard session == .active, rotationEnabled, request.generation == generation, request.rotationRevision == rotationRevision
            else { return false }
        }
        if let single = request.single { return displayPicks[single] == request.sequence }
        return sequence == request.sequence
    }

    /// Called only when at least one display changed. Only a successful manual pick for all displays
    /// in the current feed can stand in for the daily image.
    mutating func recordChange(_ request: Request, generation: Int, mainSucceeded: Bool) -> Bool {
        desktopChanges += 1
        if request.reason != .folderMove { changesExcludingMoves += 1 }
        guard request.reason == .user, request.target == .allScreens, request.generation == generation, mainSucceeded else { return false }
        lastSuccessfulPick = request.sequence
        return true
    }

    mutating func finish(_ request: Request) {
        if let single = request.single, displayPicks[single] == request.sequence { displayPicks[single] = nil }
        if request.reason == .user { endUserChoice() }
    }

    func onlyOneRequest(since start: Int) -> Bool { sequence == start + 1 }

    mutating func invalidateAll() {
        sequence += 1
        displayPicks.removeAll()
    }
}
