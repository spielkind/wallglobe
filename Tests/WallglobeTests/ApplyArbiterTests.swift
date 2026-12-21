import Testing

@testable import Wallglobe

@Suite @MainActor struct ApplyArbiterTests {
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

    @Test func aFailedOrPartialChoiceDoesNotConsumeTheDailyImage() {
        var arbiter = ApplyArbiter()
        let forced = arbiter.lastSuccessfulPick
        arbiter.beginUserChoice()
        let failed = arbiter.begin(.allScreens, reason: .user, generation: 1)
        arbiter.finish(failed)
        #expect(!arbiter.allowsDaily(applyNewestAfter: forced, pending: true))
        arbiter.endUserChoice()
        let partial = arbiter.begin(.allScreens, reason: .user, generation: 1)
        let accepted = arbiter.recordChange(partial, generation: 1, mainSucceeded: false)
        arbiter.finish(partial)
        #expect(!accepted && arbiter.allowsDaily(applyNewestAfter: forced, pending: false))
        let chosen = arbiter.begin(.allScreens, reason: .user, generation: 1)
        let succeeded = arbiter.recordChange(chosen, generation: 1, mainSucceeded: true)
        arbiter.finish(chosen)
        #expect(succeeded && !arbiter.allowsDaily(applyNewestAfter: forced, pending: false))
        #expect(arbiter.allowsDaily(applyNewestAfter: nil, pending: true))
    }

    @Test func aManualPickFromThePreviousFeedDoesNotConsumeTheNewFeedsDailyImage() {
        var arbiter = ApplyArbiter()
        let pick = arbiter.begin(.allScreens, reason: .user, generation: 1)
        let atFeedChange = arbiter.lastSuccessfulPick
        let accepted = arbiter.recordChange(pick, generation: 2, mainSucceeded: true)
        arbiter.finish(pick)
        #expect(!accepted)
        #expect(arbiter.allowsDaily(applyNewestAfter: atFeedChange, pending: false))
    }

    @Test func automaticRequestsRequireAnActiveSessionAndCurrentSettings() {
        for reason: ApplyArbiter.Reason in [.user, .folderMove, .daily, .rotation] {
            var arbiter = ApplyArbiter()
            let request = arbiter.begin(.allScreens, reason: reason, generation: 1)
            func allowed(_ session: ApplyArbiter.Session, generation: Int = 1, daily: Bool = true, rotation: Bool = true) -> Bool {
                arbiter.isCurrent(request, generation: generation, session: session, autoChange: daily, rotationEnabled: rotation)
            }
            #expect(allowed(.active) && !allowed(.inactive))
            let manual = reason == .user || reason == .folderMove
            #expect(allowed(.asleep) == manual && allowed(.active, generation: 2) == manual)
            #expect(allowed(.active, daily: false) == (reason != .daily))
            #expect(allowed(.active, rotation: false) == (reason != .rotation))
            arbiter.rotationSettingsChanged()
            #expect(allowed(.active) == (reason != .rotation))
        }
    }

    @Test func aFolderMoveIgnoresAnotherMovesCompletionButNotAUsersChange() {
        var arbiter = ApplyArbiter()
        let first = arbiter.begin(.screen(1), reason: .folderMove, generation: 1)
        let duringMove = arbiter.folderCheckpoint
        let selected = arbiter.recordChange(first, generation: 1, mainSucceeded: true)
        arbiter.finish(first)
        #expect(!selected && duringMove == arbiter.folderCheckpoint)
        let pick = arbiter.begin(.screen(2), reason: .user, generation: 1)
        let duringPick = arbiter.folderCheckpoint
        let allScreens = arbiter.recordChange(pick, generation: 1, mainSucceeded: true)
        arbiter.finish(pick)
        #expect(!allScreens && duringPick != arbiter.folderCheckpoint)
    }
}
