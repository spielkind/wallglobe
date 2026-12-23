import Foundation

/// Decides what a check has to do at a given time, from what is known about the feed and earlier checks.
nonisolated struct FeedSchedule {
    enum Step {
        case nothing
        /// Only the image is outstanding. A second Spotlight fetch would pick different ones instead.
        case setImage
        case fetch
    }

    /// Between two attempts, unless the user asks.
    static let pause: TimeInterval = 10 * 60

    let now: Date
    let source: Source
    let history: [Wallpaper]
    let autoChange: Bool
    /// The newest image of the last successful check.
    let checkedImageID: String?
    /// The last daily image that was set, or that a choice of the user stood in for.
    let handledImageID: String?
    let lastCheck: Date?
    let lastAttempt: Date?

    var published: [Wallpaper] { history.filter { $0.isPublished(at: now) } }

    /// A new image that couldn't be applied yet (download failed or was cancelled by sleep): it is retried.
    var imageIsPending: Bool { autoChange && published.first.map { $0.id != handledImageID } == true }

    var feedIsDue: Bool {
        // Another feed was chosen, or the history of the last check failed to reach the disk before quitting
        guard let newest = history.first, newest.id == checkedImageID else { return true }
        let next = Plan.nextPublication(in: history, source: source, now: now)
        return Plan.isFeedDue(source: source, lastCheck: lastCheck, nextPublication: next, now: now)
    }

    func step(force: Bool, automatic: Bool) -> Step {
        let onlyImage = imageIsPending && !feedIsDue
        if !force, isPausing || !(imageIsPending || feedIsDue) { return .nothing }
        return automatic && onlyImage ? .setImage : .fetch
    }

    private var isPausing: Bool { lastAttempt.map { (0..<Self.pause).contains(now.timeIntervalSince($0)) } == true }
}
