import Foundation
import Testing
@testable import HerdrKit

struct StartOutcomeTests {
    @Test func errorsAreClassified() {
        #expect(StartFailure.classify(RPCError.server(code: 1, message: "no such folder"), machine: "mac") == .refused("no such folder"))
        #expect(StartFailure.classify(RPCError.closed, machine: "mac") == .notConnected(machine: "mac"))
        #expect(StartFailure.classify(RPCError.timeout, machine: "mac") == .mayHaveStarted(machine: "mac"))
        let other = RPCError.subscribed
        #expect(StartFailure.classify(other, machine: "mac") == .unexpected(other.localizedDescription))
    }

    @Test func aStartFailureStaysItself() {
        let failure = StartFailure.startedElsewhere(asked: "mini", on: "mac")
        #expect(StartFailure.classify(failure, machine: "x") == failure)
    }

    @Test func onlyAPossibleSessionBlocksASecondStart() {
        #expect(StartFailure.mayHaveStarted(machine: "mac").mayHaveStarted)
        #expect(StartFailure.startedElsewhere(asked: "mini", on: "mac").mayHaveStarted)
        for failure: StartFailure in [.noTarget, .notConnected(machine: "mac"), .refused("no"), .unexpected("odd")] {
            #expect(!failure.mayHaveStarted)
        }
    }

    @Test func everyFailureSaysSomething() {
        #expect(StartFailure.refused("no such folder").message == "no such folder")
        #expect(!StartFailure.refused("").message.isEmpty)
        #expect(StartFailure.noTarget.message.contains("Choose a machine"))
        #expect(StartFailure.notConnected(machine: "mac").message.contains("mac"))
        #expect(StartFailure.mayHaveStarted(machine: "mac").message.contains("Check the list"))
        let elsewhere = StartFailure.startedElsewhere(asked: "mini", on: "mac")
        #expect(elsewhere.message.contains("mini") && elsewhere.message.contains("under mac"))
        #expect(elsewhere.localizedDescription == elsewhere.message)
    }

    @Test func aBoundedWaitGivesUpWithoutCancellingTheTask() async {
        #expect(await Task { 1 }.value(within: .seconds(5)) == 1)
        let slow = Task<Int, Never> {
            try? await Task.sleep(for: .milliseconds(300))
            return Task.isCancelled ? 0 : 2
        }
        #expect(await slow.value(within: .milliseconds(10)) == nil)
        #expect(await slow.value == 2)
    }
}
