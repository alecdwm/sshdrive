import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Foundation
import Index
import Testing

/// The agent's upkeep of a location's index (docs/design/item-index.md): the anchors are
/// pruned when the location starts and once a day after that, on the clock that counts
/// sleep, and an anchor the system held from before a prune is answered
/// `.syncAnchorExpired` and followed by one full sweep.
extension AgentScenarios {

    @Suite struct IndexUpkeepScenarios {

        /// Whether the system, holding `anchor`, would be told it has expired.
        private static func isExpired(_ anchor: Int64, _ harness: ResilienceHarness) async
            -> Bool
        {
            guard let runtime = try? await harness.currentRuntime() else { return false }
            do {
                _ = try await runtime.workingSetChanges(since: anchor)
                return false
            } catch let error as IndexError {
                return error == .syncAnchorExpired
            } catch {
                return false
            }
        }

        private static func lastCycle(_ harness: ResilienceHarness) async -> [String: Any] {
            await harness.detectorStatus()["lastCycle"] as? [String: Any] ?? [:]
        }

        private static func cycles(_ harness: ResilienceHarness) async -> Int {
            await harness.detectorStatus()["cycles"] as? Int ?? 0
        }

        private static let expiryReason = "working-set anchor expired"

        // MARK: E9 - Pruning expires an anchor the system held, and the agent sweeps once

        /// **E9** - two changes reach the index and the system has read neither; the Mac
        /// then sleeps 31 days. The day the upkeep waits counts sleep, so the anchors are
        /// pruned at the wake, the newest kept. The anchor the system holds is answered
        /// `.syncAnchorExpired`, while one at the newest anchor before the sleep is not. The
        /// expiry is then reported as the extension reports it: the catch-up walk lists the
        /// root set at once, a change nothing had listed yet becomes an anchor after the
        /// fresh one and the working set is signalled, and the detector's next cycle is the
        /// one full sweep that names the expiry (A5).
        @Test func e9APrunedAnchorExpiresAndTheAgentSweepsOnce() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                let settled = try await harness.start()
                #expect(settled, "E9: the location is at the sweep tier")
                let runtime = try await harness.currentRuntime()
                let held = try await runtime.currentSequence()

                harness.host.writeFile("e9-a.txt", text: "a\n")
                harness.host.writeFile("e9-b.txt", text: "b\n")
                let seen = try await harness.run(
                    until: {
                        let a = await harness.indexRow("e9-a.txt")
                        let b = await harness.indexRow("e9-b.txt")
                        return a != nil && b != nil
                    },
                    within: 120)
                #expect(seen, "E9: the sweep found both files")
                let newestBeforeSleep = try await runtime.currentSequence()
                #expect(newestBeforeSleep >= held + 2, "E9: two anchors past the held one")
                #expect(await Self.isExpired(held, harness) == false)

                try await harness.sleepMac()
                harness.passTimeAsleep(31 * 86400)
                try await harness.wakeMac()
                let pruned = try await harness.run(
                    until: { await Self.isExpired(held, harness) }, within: 60)
                #expect(pruned, "E9: the anchors were pruned at the wake, not a day after it")
                try await harness.run(for: 120)
                #expect(
                    await Self.isExpired(newestBeforeSleep, harness) == false,
                    "E9: a system that had read everything is not expired by a prune")

                // The extension answers `.syncAnchorExpired`, hands the system a fresh
                // anchor and reports it. Nothing has listed `e9-c.txt` yet: the detector
                // is held for the length of the report.
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                await detector.setPaused(true)
                harness.host.writeFile("e9-c.txt", text: "c\n")
                let fresh = try await runtime.currentSequence()
                let signalsBefore = Self.workingSetSignals(harness)
                let manager = harness.manager
                let locationID = harness.location.id
                let changes = try await harness.perform("the expiry report") {
                    try await manager.workingSetAnchorExpired(
                        locationID: locationID, freshAnchor: String(fresh))
                }
                #expect(changes >= 1, "E9: the catch-up walk found the new file")
                let page = try await runtime.workingSetChanges(since: fresh)
                #expect(
                    page.items.contains { $0.filename == "e9-c.txt" },
                    "E9: the new file is an anchor after the fresh one")
                #expect(
                    Self.workingSetSignals(harness) > signalsBefore,
                    "E9: the working set is signalled for it")

                // The detector's next cycle is the full sweep, and it names the expiry once.
                await detector.setPaused(false)
                let swept = try await harness.run(
                    until: {
                        (await Self.lastCycle(harness)["reason"] as? String)?
                            .contains(Self.expiryReason) == true
                    },
                    within: 700)
                #expect(swept, "E9: the next cycle is a full sweep for the expiry")
                #expect(await Self.lastCycle(harness)["full"] as? Bool == true)
                let cyclesAtSweep = await Self.cycles(harness)
                let another = try await harness.run(
                    until: { await Self.cycles(harness) > cyclesAtSweep }, within: 700)
                #expect(another, "E9: the detector runs on after the sweep")
                #expect(
                    (await Self.lastCycle(harness)["reason"] as? String)?
                        .contains(Self.expiryReason) != true,
                    "E9: one expiry, one full sweep")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// **E9** - the Mac is off for 31 days. The anchors from before the reboot are
        /// aged on the wall clock, the location's start prunes them, the newest kept, and
        /// the anchor the system held from before them is answered `.syncAnchorExpired`.
        @Test func e9TheLocationsStartPrunesTheAnchorsOfAnEarlierBoot() async throws {
            let harness = try ResilienceHarness(shipsHelper: false)
            do {
                try await harness.start()
                let runtime = try await harness.currentRuntime()
                let held = try await runtime.currentSequence()
                harness.host.writeFile("e9-a.txt", text: "a\n")
                harness.host.writeFile("e9-b.txt", text: "b\n")
                try await harness.run(
                    until: {
                        let a = await harness.indexRow("e9-a.txt")
                        let b = await harness.indexRow("e9-b.txt")
                        return a != nil && b != nil
                    },
                    within: 120)
                let newestBeforeReboot = try await runtime.currentSequence()

                try await harness.rebootMac(downFor: 31 * 86400)
                #expect(
                    await Self.isExpired(held, harness),
                    "E9: the start pruned the anchors of the earlier boot")
                #expect(
                    await Self.isExpired(newestBeforeReboot, harness) == false,
                    "E9: the newest anchor stays")
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        private static func workingSetSignals(_ harness: ResilienceHarness) -> Int {
            let locationID = harness.location.id
            return harness.replica.calls.filter {
                if case .signalEnumerator(let location, _) = $0 { return location == locationID }
                return false
            }.count
        }
    }
}
