import Synchronization

/// One active feed check and at most one coalesced successor. All transitions are synchronous.
struct RefreshQueue {
    /// Joined callers share the result. Their cancellation handlers can run off the main actor.
    final class Request {
        private(set) var force: Bool
        private(set) var applyNewestAfter: Int?
        private(set) var automatic: Bool
        var result: Result<Void, WallglobeError> = .failure(.failed)
        nonisolated private let callers = Mutex(1)

        init(force: Bool, applyNewestAfter: Int? = nil, automatic: Bool) {
            self.force = force
            self.applyNewestAfter = applyNewestAfter
            self.automatic = automatic
        }

        var wanted: Bool { callers.withLock { $0 > 0 } }
        nonisolated func withdraw() { callers.withLock { $0 -= 1 } }

        fileprivate func join(_ other: Request) -> Bool {
            let joined = callers.withLock { count in
                guard count > 0 else { return false }
                count += 1
                return true
            }
            guard joined else { return false }
            force = force || other.force
            applyNewestAfter = other.applyNewestAfter ?? applyNewestAfter
            automatic = automatic && other.automatic
            return true
        }
    }

    enum FollowUp {
        case refresh(Request)
        case network(usable: Bool)
        case idle
        case superseded
    }

    enum Pause {
        case unchanged
        case cancelled(resume: Request?)
    }

    private var active: (request: Request, task: Task<Void, Never>)?
    private var pending: Request?
    private var networkReturned: Bool?
    var currentTask: Task<Void, Never>? { active?.task }
    var isRunning: Bool { active != nil }
    func isCurrent(_ request: Request) -> Bool { active?.request === request }

    /// Only the first request starts work. Subsequent requests get the handle they actually joined.
    @discardableResult
    mutating func enqueue(_ request: Request, start: () -> Task<Void, Never>) -> Request {
        if active == nil {
            active = (request, start())
            return request
        }
        if let pending, pending.join(request) { return pending }
        pending = request
        return request
    }

    /// The check in flight may still fail for lack of network. Keep the most usable return event.
    mutating func deferNetworkReturn(usable: Bool) -> Bool {
        guard isRunning else { return false }
        networkReturned = networkReturned == true || usable
        return true
    }

    mutating func finish(_ request: Request) -> FollowUp {
        guard isCurrent(request) else { return .superseded }
        active = nil
        let next = pending
        pending = nil
        if let next, next.wanted { return .refresh(next) }
        if let usable = networkReturned {
            networkReturned = nil
            return .network(usable: usable)
        }
        return .idle
    }

    /// Sleep must not discard a queued user action. A user switch must not run it in another session.
    mutating func pause(sessionInactive: Bool) -> Pause {
        networkReturned = nil
        guard active?.request.automatic == true else { return .unchanged }
        let resume = pending.flatMap { !sessionInactive && !$0.automatic && $0.wanted ? $0 : nil }
        cancel()
        return .cancelled(resume: resume)
    }

    mutating func cancel() {
        active?.task.cancel()
        active = nil
        pending = nil
        networkReturned = nil
    }
}
