import Testing

@testable import Wallglobe

@Suite @MainActor struct ApplyArbiterTests {
    @Test func preparingANewChoiceAlreadySupersedesAnOlderDownload() {
        var arbiter = ApplyArbiter()
        let old = arbiter.begin(.allScreens, reason: .user, generation: 1)
        let preparing = arbiter.begin(.allScreens, reason: .user, generation: 1)
        #expect(!arbiter.isCurrent(old, generation: 1, session: .active, autoChange: true, rotationEnabled: true))
        arbiter.finish(old)
        #expect(arbiter.userIsChoosing)
        arbiter.finish(preparing)
        #expect(!arbiter.userIsChoosing)
    }

    @Test func completingAnOlderPickCannotClearItsReplacementOrAnotherDisplay() {
        var arbiter = ApplyArbiter()
        func current(_ request: ApplyArbiter.Request) -> Bool {
            arbiter.isCurrent(request, generation: 1, session: .active, autoChange: true, rotationEnabled: true)
        }
        let old = arbiter.begin(.screen(1), reason: .user, generation: 1)
        let side = arbiter.begin(.screen(2), reason: .user, generation: 1)
        let replacement = arbiter.begin(.screen(1), reason: .user, generation: 1)
        #expect(!current(old) && current(side) && current(replacement))
        arbiter.finish(old)
        #expect(current(side) && current(replacement))
        let all = arbiter.begin(.allScreens, reason: .user, generation: 1)
        #expect(!current(side) && !current(replacement) && current(all))
        arbiter.finish(replacement)
        arbiter.finish(side)
        #expect(arbiter.userIsChoosing)
        arbiter.invalidateAll()
        #expect(!current(all))
        arbiter.finish(all)
        #expect(!arbiter.userIsChoosing)
    }

    @Test func onlyASuccessfulChoiceForAllDisplaysInThisFeedStandsInForTheDailyImage() {
        var arbiter = ApplyArbiter()
        let all = arbiter.begin(.allScreens, reason: .user, generation: 1)
        #expect(arbiter.standsInForDaily(all, generation: 1, mainSucceeded: true))
        #expect(!arbiter.standsInForDaily(all, generation: 1, mainSucceeded: false))
        #expect(!arbiter.standsInForDaily(all, generation: 2, mainSucceeded: true), "the feed was switched meanwhile")
        let one = arbiter.begin(.screen(1), reason: .user, generation: 1)
        let rotation = arbiter.begin(.allScreens, reason: .rotation, generation: 1)
        #expect(!arbiter.standsInForDaily(one, generation: 1, mainSucceeded: true))
        #expect(!arbiter.standsInForDaily(rotation, generation: 1, mainSucceeded: true))
    }

    @Test func automaticRequestsRequireAnActiveSessionAndCurrentSettings() {
        for reason: ApplyArbiter.Reason in [.user, .daily, .rotation] {
            var arbiter = ApplyArbiter()
            let request = arbiter.begin(.allScreens, reason: reason, generation: 1)
            func allowed(_ session: DesktopSession, generation: Int = 1, daily: Bool = true, rotation: Bool = true) -> Bool {
                arbiter.isCurrent(request, generation: generation, session: session, autoChange: daily, rotationEnabled: rotation)
            }
            #expect(allowed(.active) && !allowed(.inactive))
            let manual = reason == .user
            #expect(allowed(.asleep) == manual && allowed(.active, generation: 2) == manual)
            #expect(allowed(.active, daily: false) == (reason != .daily))
            #expect(allowed(.active, rotation: false) == (reason != .rotation))
            arbiter.rotationSettingsChanged()
            #expect(allowed(.active) == (reason != .rotation))
        }
    }

    @Test func onlyRotationDependsOnTheRotationSettingsButBothYieldToANewChoice() {
        var arbiter = ApplyArbiter()
        let initial = arbiter.checkpoint
        arbiter.rotationSettingsChanged()
        #expect(!arbiter.canRotate(since: initial) && arbiter.canReapply(since: initial))
        let current = arbiter.checkpoint
        let choice = arbiter.begin(.screen(1), reason: .user, generation: 1)
        arbiter.finish(choice)
        #expect(!arbiter.canRotate(since: current) && !arbiter.canReapply(since: current))
    }
}
