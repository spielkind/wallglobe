import Foundation
import Testing

@testable import Wallglobe

/// When a background check may use the network: Bing right after the next publication (then every
/// 30 minutes until the image is there), Spotlight once a day.
@Suite struct SchedulingTests {
    let publication = ISO8601DateFormatter().date(from: "2026-12-09T23:00:00Z")!
    var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    func bing(lastCheck: Date?, now: Date) -> Bool {
        WallpaperStore.isDue(source: .bing, lastCheck: lastCheck, nextPublication: publication, now: now, calendar: utc)
    }

    @Test func neverCheckedIsDue() {
        #expect(bing(lastCheck: nil, now: publication))
    }

    @Test func notBeforeThePublication() {
        let last = publication.addingTimeInterval(-6 * 3600)
        #expect(!bing(lastCheck: last, now: publication.addingTimeInterval(-60)))
    }

    @Test func onceRightAfterThePublication() {
        let last = publication.addingTimeInterval(-6 * 3600)
        #expect(bing(lastCheck: last, now: publication.addingTimeInterval(60)))
    }

    @Test func thenEvery30MinutesUntilTheImageIsThere() {
        let last = publication.addingTimeInterval(5 * 60)
        #expect(!bing(lastCheck: last, now: publication.addingTimeInterval(20 * 60)))
        #expect(bing(lastCheck: last, now: publication.addingTimeInterval(36 * 60)))
    }

    @Test func clockSetBackIsDue() {
        #expect(bing(lastCheck: publication.addingTimeInterval(3600), now: publication))
    }

    @Test func withoutPublicationTimeHourly() {
        let now = publication
        #expect(!WallpaperStore.isDue(source: .bing, lastCheck: now.addingTimeInterval(-30 * 60), nextPublication: nil, now: now))
        #expect(WallpaperStore.isDue(source: .bing, lastCheck: now.addingTimeInterval(-61 * 60), nextPublication: nil, now: now))
    }

    @Test func spotlightOncePerDay() {
        let morning = ISO8601DateFormatter().date(from: "2026-12-10T08:00:00Z")!
        #expect(
            !WallpaperStore.isDue(
                source: .spotlight, lastCheck: morning, nextPublication: nil, now: morning.addingTimeInterval(10 * 3600), calendar: utc))
        #expect(
            WallpaperStore.isDue(
                source: .spotlight, lastCheck: morning, nextPublication: nil, now: morning.addingTimeInterval(17 * 3600), calendar: utc))
    }
}
