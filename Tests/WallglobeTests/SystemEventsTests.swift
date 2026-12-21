import AppKit
import Testing

@testable import Wallglobe

@Suite @MainActor struct SystemEventsTests {
    @Test func aCheckWaitsUntilEveryAbsenceHasEnded() async throws {
        let system = TestSystem(), events = SystemEvents(system.hooks)
        defer { events.stop() }
        var checks = 0, sessions: [DesktopSession] = []
        events.start(check: { checks += 1 }, reapply: {}) { [weak events] _ in
            if let events { sessions.append(events.session) }
        }
        let check = try #require(system.schedulers["check"])
        system.post(NSWorkspace.willSleepNotification)
        system.post(NSWorkspace.screensDidSleepNotification)
        system.post(NSWorkspace.sessionDidResignActiveNotification)
        system.post(NSWorkspace.screensDidWakeNotification)
        #expect(await check.run() == .finished)
        system.post(NSWorkspace.sessionDidBecomeActiveNotification)
        #expect(await check.run() == .finished)
        #expect(checks == 0)
        system.post(NSWorkspace.didWakeNotification)
        #expect(sessions == [.asleep, .asleep, .inactive, .inactive, .asleep, .active])
        #expect(await check.run() == .finished)
        #expect(checks == 1)
    }

    @Test func aLateCallbackCannotRunAnOldOrStoppedSchedule() async throws {
        let system = TestSystem(), events = SystemEvents(system.hooks)
        defer { events.stop() }
        var rotations: [Int] = []
        events.scheduleRotation(minutes: 60) { rotations.append(60) }
        let first = try #require(system.schedulers["rotate"])
        events.scheduleRotation(minutes: 120) { rotations.append(120) }
        let second = try #require(system.schedulers["rotate"])
        #expect(first.invalidated)
        #expect(await first.run() == .finished)
        second.deferring = true
        #expect(await second.run() == .deferred)
        second.deferring = false
        #expect(await second.run() == .finished)
        events.stop()
        #expect(second.invalidated)
        #expect(await second.run() == .finished)
        #expect(rotations == [120])
    }

    @Test func networkReturnsDistinguishFeedAccessFromBackgroundTransfers() async throws {
        let system = TestSystem(), events = SystemEvents(system.hooks)
        defer { events.stop() }
        var changes: [SystemEvents.Change] = []
        events.start(check: {}, reapply: {}) { changes.append($0) }
        system.network(satisfied: true, usable: true)
        system.network(satisfied: false, usable: false)
        system.network(satisfied: true, usable: false)
        system.network(satisfied: true, usable: false)
        system.network(satisfied: true, usable: true)
        try #require(await system.networkChangesHandled())
        #expect(changes == [.networkReturned(usable: false), .networkReturned(usable: true)])
    }

    @Test func layoutChangesAreImmediateButOnlyTheSettledDesktopIsReapplied() async throws {
        let system = TestSystem(), events = SystemEvents(system.hooks)
        defer { events.stop() }
        var changes: [SystemEvents.Change] = []
        var reapplied = 0
        events.start(check: {}, reapply: { reapplied += 1 }) { changes.append($0) }
        let volume = URL(filePath: "/Volumes/Photos")
        system.workspace.post(name: NSWorkspace.didUnmountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: volume])
        system.post(NSWorkspace.activeSpaceDidChangeNotification)
        system.app.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(changes == [.volumeUnmounted(volume), .spaceChanged, .displaysChanged])
        #expect(reapplied == 0)
        try #require(await eventually { reapplied == 1 })
        events.stop()
        system.post(NSWorkspace.didMountNotification)
        system.app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(changes.count == 3 && reapplied == 1)
    }
}
