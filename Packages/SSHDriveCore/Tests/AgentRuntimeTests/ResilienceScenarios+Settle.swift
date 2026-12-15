import AgentRuntime
import AgentRuntimeTestSupport
import Foundation
import Index
import Testing

/// What the harness counts as a step that never settled: work that moves a counter at
/// every look, and not a machine that stalls or a test process starved of a processor.
extension AgentScenarios.ResilienceScenarios {

    // MARK: The wait on its own

    /// Activity that moves at every look ends the wait at the limit, unsettled, however
    /// quickly the looks come.
    @Test func activityAtEveryLookEndsTheWaitAtItsLimit() async {
        var readings = 0
        let (settled, looks) = await ResilienceHarness.settle(
            quietLooks: 3, lookLimit: 1000,
            activity: {
                readings += 1
                return [readings]
            },
            pause: {})
        #expect(!settled)
        #expect(looks == 1000)
    }

    /// Work that ends settles however long the machine takes over it: eighty looks of
    /// activity, each pausing 30 ms of real time rather than one, then quiet.
    @Test func finiteWorkOnASlowMachineSettles() async {
        var readings = 0
        let (settled, looks) = await ResilienceHarness.settle(
            quietLooks: 3, lookLimit: 1000,
            activity: {
                readings += 1
                return [min(readings, 81)]
            },
            pause: { try? await Task.sleep(nanoseconds: 30_000_000) })
        #expect(settled)
        #expect(looks == 83)
    }

    // MARK: In a scenario

    /// The agent reads the root's row from the index over and over without waiting on the
    /// clock, as a loop that polls instead of sleeping would. Every look of every step
    /// meets new index statements, so each step is counted once it has taken
    /// `settleLookLimit` looks, the run still reaches its end, and `converged()` reports
    /// the steps.
    ///
    /// Listing the root in a loop is no such loop: on the build VM it parks on the driven
    /// clock after about 900 listings and waits for the next step (macOS 27.2,
    /// 2026-12-15).
    @Test func aBusyLoopInTheAgentIsReportedAsNeverSettling() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            let runtime = try await harness.currentRuntime()
            let stop = StopFlag()
            let loop = Task {
                while !stop.isSet {
                    _ = try? await runtime.snapshot(identifier: IndexWriter.rootIdentifier)
                    await Task.yield()
                }
            }
            try await harness.run(for: 1)
            let counted = harness.unsettledSteps
            stop.set()
            await loop.value
            #expect(counted > 0, "no step of the busy loop was counted")
            let violations = await harness.converged()
            #expect(
                violations.contains {
                    $0 == "effort: \(harness.unsettledSteps) step(s) never settled: something is busy without waiting on the clock"
                },
                "converged() reports \(violations)")
        }
    }

    /// The machine stalls as the agent finds its connection gone: the second and third
    /// looks after the drop pause for 2.5 s of real time each, as long as a thousand
    /// looks or more on an idle machine. Both fall in the first settle, which needs three
    /// looks at the least. A stall is not work: no step is counted, and the
    /// location converges.
    @Test func aMachineThatStallsCountsNoStepAsNeverSettling() async throws {
        await Self.scenario { harness in
            try await harness.run(for: 10)
            let looks = LookCount()
            harness.settlePause = { nanoseconds in
                let look = looks.next()
                let stall = look == 2 || look == 3
                try? await Task.sleep(nanoseconds: stall ? 2_500_000_000 : nanoseconds)
            }
            harness.host.severConnections()
            Self.changeTheServer(harness)
            #expect(try await Self.runUntilReconnected(harness, within: 180))
            #expect(harness.unsettledSteps == 0)
            try await harness.run(for: Self.quiet)
            await Self.expectConverged(harness)
        }
    }
}

private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// The looks a harness has taken since a scenario set its pause, counted from 1.
private final class LookCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
}
