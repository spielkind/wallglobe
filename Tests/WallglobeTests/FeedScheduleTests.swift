import Foundation
import Testing

@testable import Wallglobe

/// What a check does, depending on the feed, the outstanding image and the last attempt.
@Suite struct FeedScheduleTests {
    let now = ISO8601DateFormatter().date(from: "2026-12-10T12:00:00Z")!

    /// By default the newest image was fetched and set an hour ago and the next one is hours away.
    func schedule(
        newest: String = "today", autoChange: Bool = true, checked: String? = "today", applied: String? = "today",
        publishedAgo: TimeInterval = 12 * 3600, attemptedAgo: TimeInterval = 3600, retryDelay: TimeInterval = 600
    ) -> FeedSchedule {
        let image = { bingSample($0, published: now.addingTimeInterval(-publishedAgo)) }
        return FeedSchedule(
            now: now, source: .bing, history: [image(newest)], autoChange: autoChange,
            checkedImageID: checked.map { image($0).id }, autoAppliedID: applied.map { image($0).id },
            lastCheck: now.addingTimeInterval(-3600), lastAttempt: now.addingTimeInterval(-attemptedAgo),
            retryDelay: retryDelay)
    }

    @Test func nothingIsDueWhileTheNewestImageIsSet() {
        #expect(schedule().step(force: false, automatic: true) == .nothing)
        #expect(schedule().step(force: false, automatic: false) == .nothing)
        #expect(schedule().step(force: true, automatic: true) == .fetch)
        #expect(schedule().step(force: true, automatic: false) == .fetch)
    }

    @Test func anOutstandingImageIsSetWithoutFetchingUnlessTheUserAsks() {
        let pending = schedule(applied: "yesterday")
        #expect(pending.step(force: false, automatic: true) == .setImage)
        #expect(pending.step(force: true, automatic: true) == .setImage)
        #expect(pending.step(force: true, automatic: false) == .fetch)
        #expect(schedule(autoChange: false, applied: "yesterday").step(force: false, automatic: true) == .nothing)
    }

    @Test func aDueFeedIsFetchedEvenWithAnOutstandingImage() {
        let due = schedule(applied: "yesterday", publishedAgo: 25 * 3600)
        #expect(due.step(force: false, automatic: true) == .fetch)
        #expect(due.step(force: true, automatic: true) == .fetch)
    }

    @Test func aHistoryOtherThanTheCheckedOneIsFetchedAgain() {
        #expect(schedule(newest: "yesterday", applied: "yesterday").step(force: false, automatic: true) == .fetch)
    }

    @Test func withoutARecordedCheckOnlyAnOutstandingImageNeedsAFetch() {
        #expect(schedule(checked: nil, applied: "yesterday").step(force: false, automatic: true) == .fetch)
        #expect(schedule(checked: nil).step(force: false, automatic: true) == .nothing)
    }

    @Test func thePauseAfterAnAttemptHoldsBackEverythingButForcedChecks() {
        let image = schedule(applied: "yesterday", attemptedAgo: 599)
        #expect(image.step(force: false, automatic: true) == .nothing)
        #expect(image.step(force: true, automatic: true) == .setImage)
        #expect(schedule(publishedAgo: 25 * 3600).step(force: false, automatic: true) == .fetch)
        #expect(schedule(publishedAgo: 25 * 3600, attemptedAgo: 599).step(force: false, automatic: true) == .nothing)
        #expect(schedule(applied: "yesterday", attemptedAgo: 600).step(force: false, automatic: true) == .setImage)
        #expect(schedule(applied: "yesterday", attemptedAgo: 600, retryDelay: 1200).step(force: false, automatic: true) == .nothing)
    }

    @Test func anAttemptInTheFutureDoesNotPauseChecks() {
        #expect(schedule(applied: "yesterday", attemptedAgo: -60).step(force: false, automatic: true) == .setImage)
    }

    @Test func aPreviewIsNeitherPublishedNorOutstanding() {
        let today = bingSample("today", published: now.addingTimeInterval(-3600))
        let next = bingSample("next", published: now.addingTimeInterval(3600))
        let schedule = FeedSchedule(
            now: now, source: .bing, history: [next, today], autoChange: true, checkedImageID: next.id, autoAppliedID: today.id,
            lastCheck: now, lastAttempt: nil, retryDelay: 600)
        #expect(schedule.published == [today])
        #expect(schedule.step(force: false, automatic: true) == .nothing)
    }
}
