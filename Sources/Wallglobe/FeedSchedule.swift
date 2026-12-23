import Foundation

/// Decides what a check has to do at a given time, from what is known about the feed and earlier checks.
nonisolated struct FeedSchedule {
    enum Step {
        case nothing
        /// Only the image is outstanding. A second Spotlight fetch would pick different ones instead.
        case setImage
        case fetch
    }

    let now: Date
    let source: Source
    let history: [Wallpaper]
    let autoChange: Bool
    /// The newest image of the last successful check.
    let checkedImageID: String?
    /// The last daily image that was set, or that a choice of the user stood in for.
    let autoAppliedID: String?
    let lastCheck: Date?
    let lastAttempt: Date?
    let retryDelay: TimeInterval

    var published: [Wallpaper] { history.filter { $0.isPublished(at: now) } }

    /// A new image that couldn't be applied yet (download failed or was cancelled by sleep): it is retried.
    var imageIsPending: Bool { autoChange && published.first.map { $0.id != autoAppliedID } == true }

    var feedIsDue: Bool {
        // The check may have succeeded but its history failed to reach disk before quitting.
        if let checkedImageID {
            if checkedImageID != history.first?.id { return true }
        } else if imageIsPending {
            // Older versions didn't record the ID of a successful check. Validate once before retrying.
            return true
        }
        let next = Plan.nextPublication(in: history, source: source, now: now)
        return Plan.isFeedDue(source: source, lastCheck: lastCheck, nextPublication: next, now: now)
    }

    func step(force: Bool, automatic: Bool) -> Step {
        let onlyImage = imageIsPending && !feedIsDue
        if !force, isPausing || !(imageIsPending || feedIsDue) { return .nothing }
        return automatic && onlyImage ? .setImage : .fetch
    }

    private var isPausing: Bool { lastAttempt.map { (0..<retryDelay).contains(now.timeIntervalSince($0)) } == true }
}

/// A minimum interval for the existing scheduler and wake events, not an extra timer.
nonisolated struct FeedBackoff {
    private var minutes: TimeInterval = 0
    private(set) var delay: TimeInterval = 10 * 60

    mutating func failed() {
        minutes = min(max(10, minutes * 2), 300)
        if minutes > 10 { delay = minutes * 60 * .random(in: 1...1.2) }
    }
}
