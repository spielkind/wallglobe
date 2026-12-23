import Testing

@testable import Wallglobe

@Suite @MainActor struct ApplyArbiterTests {
    @Test func preparingANewChoiceAlreadySupersedesAnOlderDownload() {
        var arbiter = ApplyArbiter()
        let old = arbiter.begin(.allScreens, reason: .user, generation: 1)
        let preparing = arbiter.begin(.allScreens, reason: .user, generation: 1)
        #expect(!arbiter.isCurrent(old, session: .active))
        arbiter.finish(old)
        #expect(arbiter.userIsChoosing)
        arbiter.finish(preparing)
        #expect(!arbiter.userIsChoosing)
    }

    @Test func completingAnOlderPickCannotClearItsReplacementOrAnotherDisplay() {
        var arbiter = ApplyArbiter()
        func current(_ request: ApplyArbiter.Request) -> Bool {
            arbiter.isCurrent(request, session: .active)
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

    @Test func automaticRequestsEndWithTheirReasonAChoiceDoesnt() {
        for reason: ApplyArbiter.Reason in [.user, .daily, .rotation] {
            func survives(_ change: (inout ApplyArbiter) -> Void) -> Bool {
                var arbiter = ApplyArbiter()
                let request = arbiter.begin(.allScreens, reason: reason, generation: 1)
                #expect(arbiter.isCurrent(request, session: .active) && !arbiter.isCurrent(request, session: .inactive))
                change(&arbiter)
                return arbiter.isCurrent(request, session: .active)
            }
            #expect(survives { $0.cancelAutomatic() } == (reason == .user), "sleep, another feed")
            #expect(survives { $0.cancelDaily() } == (reason != .daily))
            #expect(survives { $0.rotationSettingsChanged() } == (reason != .rotation))
            #expect(!survives { $0.invalidateAll() })
        }
    }
}
