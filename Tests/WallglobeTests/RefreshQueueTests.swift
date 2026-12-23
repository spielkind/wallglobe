import Testing

@testable import Wallglobe

@Suite @MainActor struct RefreshQueueTests {
    @Test func onlyTheActiveCheckIsShownAsWorkingUntilItEnds() {
        var queue = RefreshQueue()
        let first = queue.enqueue(.init(force: false, automatic: true)) { Task {} }
        #expect(queue.isRunning && !queue.isWorking)
        queue.beginWork(first)
        #expect(queue.isWorking && queue.isCurrent(first))
        guard case .cancelled(resume: nil) = queue.pause(sessionInactive: false) else { Issue.record("not paused"); return }
        #expect(!queue.isRunning && !queue.isWorking)

        let second = queue.enqueue(.init(force: false, automatic: true)) { Task {} }
        queue.beginWork(first)
        #expect(!queue.isWorking)
        queue.beginWork(second)
        guard case .superseded = queue.finish(first) else { Issue.record("old check finished the new one"); return }
        #expect(queue.isWorking)
        guard case .idle = queue.finish(second) else { Issue.record("queue did not drain"); return }
        #expect(!queue.isWorking)
    }

    @Test func cancellationAfterDrainingOnlyStopsWorkWhenTheLastCallerLeaves() throws {
        var queue = RefreshQueue()
        let first = queue.enqueue(.init(force: true, automatic: false)) { Task {} }
        let a = queue.enqueue(.init(force: true, automatic: false)) { Task {} }
        let b = queue.enqueue(.init(force: true, automatic: false)) { Task {} }
        guard case .refresh(let next) = queue.finish(first) else { Issue.record("missing successor"); return }
        queue.enqueue(next) { Task {} }
        let task = try #require(queue.currentTask)
        guard case .idle = queue.finish(next) else { Issue.record("queue did not drain"); return }
        a.withdraw()
        #expect(!task.isCancelled)
        b.withdraw()
        #expect(task.isCancelled)
    }

    @Test func aJoinedRequestKeepsItsCallersAndTheMostRecentExplicitChoice() {
        var queue = RefreshQueue()
        var starts = 0
        func start() -> Task<Void, Never> {
            starts += 1
            return Task {}
        }
        let active = queue.enqueue(.init(force: false, automatic: true), start: start)
        let waiting = queue.enqueue(.init(force: true, applyNewestAfter: 4, automatic: true), start: start)
        let manual = queue.enqueue(.init(force: false, applyNewestAfter: 9, automatic: false), start: start)
        let other = queue.enqueue(.init(force: false, automatic: true), start: start)
        #expect(starts == 1 && manual === waiting && other === waiting)
        manual.withdraw()
        #expect(waiting.wanted && waiting.force && waiting.applyNewestAfter == 9 && !waiting.automatic)
        guard case .refresh(let next) = queue.finish(active) else { Issue.record("pending check lost"); return }
        #expect(next === waiting)
    }

    @Test func aWithdrawnRequestDoesNotReviveItsFlagsOrConsumeNetworkReturn() {
        var queue = RefreshQueue()
        let first = queue.enqueue(.init(force: false, automatic: true)) { Task {} }
        let abandoned = queue.enqueue(.init(force: true, automatic: false)) { Task {} }
        abandoned.withdraw()
        let firstDeferred = queue.deferNetworkReturn(usable: true)
        let secondDeferred = queue.deferNetworkReturn(usable: false)
        #expect(firstDeferred && secondDeferred)
        let replacement = queue.enqueue(.init(force: false, automatic: true)) { Task {} }
        #expect(replacement !== abandoned && replacement.automatic && !replacement.force)
        guard case .refresh(let next) = queue.finish(first) else { Issue.record("missing replacement"); return }
        queue.enqueue(next) { Task {} }
        guard case .network(usable: true) = queue.finish(next) else { Issue.record("usable network event lost"); return }
        let deferredWhileIdle = queue.deferNetworkReturn(usable: true)
        #expect(!deferredWhileIdle)
    }

    @Test(arguments: [true, false])
    func sleepKeepsAUserRequestButSwitchingSessionsDropsIt(sessionInactive: Bool) throws {
        var queue = RefreshQueue()
        let first = queue.enqueue(.init(force: false, automatic: true)) { Task {} }
        let task = try #require(queue.currentTask)
        let manual = queue.enqueue(.init(force: true, automatic: false)) { Task {} }
        guard case .cancelled(let resume) = queue.pause(sessionInactive: sessionInactive) else {
            Issue.record("automatic check not paused")
            return
        }
        #expect(task.isCancelled && !queue.isRunning)
        #expect(sessionInactive ? resume == nil : resume === manual)
        let new = queue.enqueue(.init(force: true, automatic: false)) { Task {} }
        guard case .superseded = queue.finish(first) else { Issue.record("old check finished the new one"); return }
        guard case .unchanged = queue.pause(sessionInactive: false) else { Issue.record("manual check paused"); return }
        guard case .idle = queue.finish(new) else { Issue.record("stale pending check"); return }
    }
}
