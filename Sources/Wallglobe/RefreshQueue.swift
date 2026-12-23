import Synchronization

/// One active feed check and at most one coalesced successor. All transitions are synchronous.
struct RefreshQueue {
    /// Joined callers share the result. Their cancellation handlers can run off the main actor.
    final class Request {
        private(set) var force: Bool
        private(set) var applyNewestAfter: Int?
        private(set) var automatic: Bool
        var result: Result<Void, WallglobeError> = .failure(.failed)
        nonisolated private let work = Mutex((callers: 1, task: Task<Void, Never>?.none))

        init(force: Bool, applyNewestAfter: Int? = nil, automatic: Bool) {
            self.force = force
            self.applyNewestAfter = applyNewestAfter
            self.automatic = automatic
        }

        var wanted: Bool { work.withLock { $0.callers > 0 } }
        fileprivate var task: Task<Void, Never>? { work.withLock { $0.task } }

        /// Keep cancellation connected through a post-refresh rotation, even after the queue advances.
        fileprivate func attach(_ task: Task<Void, Never>) {
            let abandoned = work.withLock {
                $0.task = task
                return $0.callers == 0
            }
            if abandoned { task.cancel() }
        }

        nonisolated func withdraw() {
            let task = work.withLock { state -> Task<Void, Never>? in
                state.callers -= 1
                return state.callers == 0 ? state.task : nil
            }
            task?.cancel()
        }

        fileprivate func join(_ other: Request) -> Bool {
            let joined = work.withLock { state in
                guard state.callers > 0 else { return false }
                state.callers += 1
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

    private enum Phase {
        case idle
        /// The check waits for the stored lists and decides whether anything is due.
        case deciding(Request)
        /// It fetches the feed or sets the image.
        case working(Request)
    }

    private var phase = Phase.idle
    private var active: Request? {
        switch phase {
        case .idle: nil
        case .deciding(let request), .working(let request): request
        }
    }
    private var pending: Request?
    private var networkReturned: Bool?
    var currentTask: Task<Void, Never>? { active?.task }
    var isRunning: Bool { active != nil }
    var isWorking: Bool { if case .working = phase { true } else { false } }
    func isCurrent(_ request: Request) -> Bool { active === request }

    /// Only the first request starts work. Subsequent requests get the handle they actually joined.
    @discardableResult
    mutating func enqueue(_ request: Request, start: () -> Task<Void, Never>) -> Request {
        if active == nil {
            phase = .deciding(request)
            request.attach(start())
            return request
        }
        if let pending, pending.join(request) { return pending }
        pending = request
        return request
    }

    /// Something is due. A check replaced meanwhile can't mark its successor.
    mutating func beginWork(_ request: Request) {
        if isCurrent(request) { phase = .working(request) }
    }

    /// The check in flight may still fail for lack of network. Keep the most usable return event.
    mutating func deferNetworkReturn(usable: Bool) -> Bool {
        guard isRunning else { return false }
        networkReturned = networkReturned == true || usable
        return true
    }

    mutating func finish(_ request: Request) -> FollowUp {
        guard isCurrent(request) else { return .superseded }
        phase = .idle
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
        guard active?.automatic == true else { return .unchanged }
        let resume = pending.flatMap { !sessionInactive && !$0.automatic && $0.wanted ? $0 : nil }
        cancel()
        return .cancelled(resume: resume)
    }

    mutating func cancel() {
        active?.task?.cancel()
        phase = .idle
        pending = nil
        networkReturned = nil
    }
}
