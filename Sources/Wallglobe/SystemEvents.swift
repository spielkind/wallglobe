import AppKit

enum DesktopSession { case active, asleep, inactive }

/// Owns the lifetime of macOS event sources. Changes are delivered synchronously on the main actor.
final class SystemEvents {
    enum Change: Equatable {
        case leaving, returning
        case volumeMounted, volumeUnmounted(URL?)
        case appActivated, spaceChanged, displaysChanged
        case networkReturned(usable: Bool)
    }

    private enum Absence { case systemAsleep, screensAsleep, sessionInactive }
    private enum Activity: String { case check, rotate }

    private let system: SystemHooks
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var schedules: [Activity: (id: UUID, scheduler: NSBackgroundActivityScheduler)] = [:]
    private var networkTask: Task<Void, Never>?
    private var reapplyTask: Task<Void, Never>?
    private var away: Set<Absence> = []

    /// Waking the screens while another user is active must not resume work.
    var session: DesktopSession {
        if away.contains(.sessionInactive) { return .inactive }
        return away.isEmpty ? .active : .asleep
    }

    init(_ system: SystemHooks) { self.system = system }

    isolated deinit { stop() }

    func start(
        check: @escaping @MainActor () async -> Void, reapply: @escaping @MainActor () async -> Void,
        onChange: @escaping @MainActor (Change) -> Void
    ) {
        guard observers.isEmpty else { return }
        let ws = system.workspaceNotifications, app = system.appNotifications
        let absences: [(Absence, leaving: Notification.Name, back: Notification.Name)] = [
            (.systemAsleep, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            (.screensAsleep, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            (.sessionInactive, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification),
        ]
        for (absence, leaving, back) in absences {
            observe(ws, leaving) { events in
                events.away.insert(absence)
                events.reapplyTask?.cancel()
                onChange(.leaving)
            }
            observe(ws, back) { events in
                events.away.remove(absence)
                onChange(.returning)
                // A display may have been connected, or its update cancelled, while the Mac was away
                if events.session == .active { events.scheduleReapply(reapply) }
            }
        }
        observe(ws, NSWorkspace.didMountNotification) { _ in onChange(.volumeMounted) }
        let token = ws.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] note in
            let volume = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            MainActor.assumeIsolated {
                guard let self, !self.observers.isEmpty else { return }
                onChange(.volumeUnmounted(volume))
            }
        }
        observers.append((ws, token))
        observe(app, NSApplication.didBecomeActiveNotification) { _ in onChange(.appActivated) }
        observe(ws, NSWorkspace.activeSpaceDidChangeNotification) { events in
            onChange(.spaceChanged)
            events.scheduleReapply(reapply)
        }
        observe(app, NSApplication.didChangeScreenParametersNotification) { events in
            onChange(.displaysChanged)
            events.scheduleReapply(reapply)
        }
        watchNetwork(onChange)
        schedule(.check, every: 60 * 60, check)
    }

    func stop() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        for schedule in schedules.values { schedule.scheduler.invalidate() }
        schedules.removeAll()
        networkTask?.cancel()
        networkTask = nil
        reapplyTask?.cancel()
        reapplyTask = nil
        away.removeAll()
    }

    private func observe(
        _ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @MainActor (SystemEvents) -> Void
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.observers.isEmpty else { return }
                action(self)
            }
        }
        observers.append((center, token))
    }

    /// A feed may use any connection. A second transition can make background image downloads possible.
    private func watchNetwork(_ onChange: @escaping @MainActor (Change) -> Void) {
        let network = system.network()
        networkTask = Task {
            var wasSatisfied = true, wasUsable = true
            for await (satisfied, usable) in network {
                guard !Task.isCancelled else { return }
                if (satisfied && !wasSatisfied) || (usable && !wasUsable) { onChange(.networkReturned(usable: usable)) }
                (wasSatisfied, wasUsable) = (satisfied, usable)
            }
        }
    }

    /// Space switches and display changes often arrive in a single burst.
    private func scheduleReapply(_ work: @escaping @MainActor () async -> Void) {
        reapplyTask?.cancel()
        reapplyTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await work()
        }
    }

    func scheduleRotation(minutes: Int, _ work: @escaping @MainActor () async -> Void) {
        schedule(.rotate, every: TimeInterval(minutes) * 60, work)
    }

    private func schedule(_ activity: Activity, every interval: TimeInterval, _ work: @escaping @MainActor () async -> Void) {
        schedules.removeValue(forKey: activity)?.scheduler.invalidate()
        guard interval > 0 else { return }
        let id = UUID()
        let scheduler = system.makeScheduler("io.github.spielkind.wallglobe.\(activity.rawValue)")
        schedules[activity] = (id, scheduler)
        scheduler.repeats = true
        scheduler.interval = interval
        scheduler.tolerance = interval / 10
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] done in
            Task { @MainActor in
                // A callback already queued when settings changed belongs to the old schedule.
                guard let self, let current = self.schedules[activity], current.id == id else { return done(.finished) }
                guard !current.scheduler.shouldDefer else { return done(.deferred) }
                guard self.session == .active else { return done(.finished) }
                await work()
                done(.finished)
            }
        }
    }
}
