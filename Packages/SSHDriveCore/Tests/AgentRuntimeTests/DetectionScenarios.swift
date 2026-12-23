import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Index
import Logging
import SFTP
import Testing
import XPCProtocols

/// The agent-side half of the change-detection scenarios: the root set's rotation and
/// caps, what counts as a touch, the cycle that eats its own interval, and the
/// mass-deletion guard's thresholds (`docs/design/testing.md`).
///
/// The `find` flavour probe, the `-mmin` fallback and what it costs, the `./name` spelling
/// of sweep roots and the sweep's own dialect live in
/// `Tests/ServerModelTests/SweepScenarios.swift`, against a real shell and a real `find`.
/// Nothing here needs a server: these are the decisions the agent makes about *when* and
/// *how much* to ask, which are pure values and index state.
extension AgentScenarios {

    @Suite struct DetectionScenarios {

        // MARK: The rotation and the caps (docs/design/root-set.md)

        /// 5,000 `materialized` roots, one tier-0 cycle: 64 of them plus the root, a
        /// rotation period of `ceil(5000/64)`, a `viewed` set capped at 256 with LRU
        /// eviction, pin roots exempt from both, and a `find` argv that has to be batched
        /// to carry the set at all.
        ///
        /// docs/design/root-set.md: "each tier 0 cycle lists every `viewed` and `pinned` root and at
        /// most 64 `materialized`-only roots, taken round-robin in order of least recent
        /// listing, so a directory holding only cached files is refreshed every
        /// `ceil(M / 64)` cycles rather than every cycle, and the cost per cycle is bounded
        /// whatever `M` is."
        ///
        /// The batching half is the *shape* of a measurement on the testbed's Debian server
        /// (GNU findutils, 2026-09-04) and not its milliseconds: what it measured is that
        /// `-cmin` and `-printf` each cost a `stat` per entry and that an ordinary
        /// incremental sweep of a million-file tree is 876 ms. What is asserted here is the
        /// consequence the design draws from it - a cycle's cost has to be bounded by
        /// something, and at tier 1 that something is the 64 KB of argv one `find`
        /// invocation may carry (docs/design/change-detection.md), which five thousand
        /// roots exceed. No timing is asserted; this box is not that server.
        @Test func theRotationAndTheCaps() throws {
            // The location root, enumerated once by the extension, plus five thousand
            // directories that hold one cached file each and nothing else.
            var entries: [RootSet.Entry] = [
                RootSet.Entry(path: Data(), reasons: [.viewed], seenOrder: 1, listedOrder: 0)
            ]
            for index in 0 ..< 5000 {
                entries.append(
                    RootSet.Entry(
                        path: Self.cacheRoot(index), reasons: [.materialized],
                        seenOrder: 0, listedOrder: 0))
            }
            var set = RootSet(entries: entries)

            #expect(RootSet.materializedPerCycle == 64)
            #expect(RootSet.viewedCap == 256)

            let cycle = set.tier0Cycle()
            #expect(cycle.count == 65, "64 materialized roots plus the root")
            #expect(cycle.contains(Data()), "the root is listed every cycle, not rotated")
            #expect(set.rotationPeriod() == 79, "ceil(5000 / 64)")
            #expect(set.rotationPeriod() == (5000 + 63) / 64)

            // A full sweep suspends the rotation for that one cycle (docs/design/change-detection.md).
            #expect(set.tier0Cycle(fullSweep: true).count == 5001)

            // The rotation really rotates: over `rotationPeriod` cycles every one of the
            // five thousand is listed, rather than the same 64 being re-picked. Each cycle
            // marks what it listed, exactly as `runPollCycle` does with `markRootListed`.
            var slot: [Data: Int] = [:]
            for (offset, entry) in set.entries.enumerated() { slot[entry.path] = offset }
            var covered: Set<Data> = []
            for round in 1 ... set.rotationPeriod() {
                for path in set.tier0Cycle() {
                    covered.insert(path)
                    if let offset = slot[path] { set.entries[offset].listedOrder = Int64(round) }
                }
            }
            #expect(covered.count == 5001, "every root, inside one rotation period")

            // The `viewed` cap, and which entries it takes: "evicting the least recently
            // enumerated" (docs/design/root-set.md).
            let viewed = RootSet(
                entries: (0 ..< 300).map {
                    RootSet.Entry(
                        path: Data("browsed/\($0)".utf8), reasons: [.viewed], seenOrder: Int64($0))
                })
            let evicted = viewed.viewedEvictions()
            #expect(evicted.count == 44, "300 - 256")
            #expect(evicted.first == Data("browsed/0".utf8), "least recently enumerated first")
            #expect(evicted.contains(Data("browsed/43".utf8)))
            #expect(!evicted.contains(Data("browsed/44".utf8)))
            #expect(!evicted.contains(Data("browsed/299".utf8)), "the newest survives")
            #expect(RootSet(entries: Array(viewed.entries.prefix(256))).viewedEvictions().isEmpty,
                    "256 is the boundary, and it does not fire at it")

            // Pin roots are exempt from both. A pin root is listed every cycle whatever
            // else it is, takes no rotation slot, and the cap - which only ever removes a
            // `viewed` reason - never touches it.
            var pinnedEntries: [RootSet.Entry] = [
                RootSet.Entry(path: Data("Pinned".utf8), reasons: [.pinned], seenOrder: 0),
                RootSet.Entry(path: Data("Pinned/deep".utf8), reasons: [.materialized], seenOrder: 0),
            ]
            pinnedEntries += (0 ..< 300).map {
                RootSet.Entry(
                    path: Data("browsed/\($0)".utf8), reasons: [.viewed], seenOrder: Int64($0))
            }
            let pinned = RootSet(entries: pinnedEntries)
            #expect(pinned.isUnderPinRoot(Data("Pinned/deep".utf8)),
                    "the recursive watch already covers it")
            #expect(!pinned.isUnderPinRoot(Data("Pinned".utf8)),
                    "the pin root is in the set on its own account")
            #expect(!pinned.isUnderPinRoot(Data("Pinned2/deep".utf8)),
                    "the separator test, so `Pinned2` is not read as a child of `Pinned`")
            #expect(pinned.tier0Cycle().contains(Data("Pinned".utf8)),
                    "a pin root is listed every cycle")
            #expect(!pinned.viewedEvictions().contains(Data("Pinned".utf8)),
                    "the cap evicts a `viewed` reason and nothing else")

            // And the argv the same set has to reach `find` through (shape only).
            let roots = (0 ..< 5000).map { Self.argvRoot($0) }
            let plan = SweepPlan(
                shallowRoots: roots, recursiveRoots: ["./Pinned"], flavour: .gnu,
                takesCmin: true, takesPrintf: true, windowMinutes: 2)
            #expect(plan.batches.count > 2, "one argv cannot carry five thousand roots")
            for batch in plan.batches {
                let bytes = batch.roots.reduce(0) { $0 + $1.utf8.count + 1 }
                #expect(bytes <= SweepPlan.argumentByteBudget, "64 KB of root arguments")
            }
            #expect(
                plan.batches.filter { !$0.recursive }.flatMap(\.roots) == roots,
                "every root exactly once, in order - a dropped root is a directory that stops being watched")
            #expect(plan.batches.filter(\.recursive).flatMap(\.roots) == ["./Pinned"])
        }

        /// Bite-proof for `theRotationAndTheCaps`: a rotation that re-picks the same
        /// 64 roots.
        ///
        /// The rotation's whole content is the `listedOrder` key: without it "at most 64
        /// materialized-only roots" is still true and the cost per cycle is still bounded,
        /// so nothing looks wrong, and 4,936 of the five thousand directories are never
        /// listed again. The old shape is run here for real against the same set.
        @Test func biteProofARotationThatRePicksTheSameSixtyFour() throws {
            var entries: [RootSet.Entry] = []
            for index in 0 ..< 5000 {
                entries.append(
                    RootSet.Entry(path: Self.cacheRoot(index), reasons: [.materialized]))
            }
            var set = RootSet(entries: entries)
            let period = set.rotationPeriod()

            /// The bitten version: the first 64 in whatever order the set holds them,
            /// which is what "take 64 a cycle" means if the least-recent-listing key is
            /// left out.
            func naiveCycle(_ set: RootSet) -> [Data] {
                set.entries.filter(\.isMaterializedOnly).prefix(RootSet.materializedPerCycle)
                    .map(\.path)
            }

            var slot: [Data: Int] = [:]
            for (offset, entry) in set.entries.enumerated() { slot[entry.path] = offset }
            var naiveCovered: Set<Data> = []
            var realCovered: Set<Data> = []
            for round in 1 ... period {
                naiveCovered.formUnion(naiveCycle(set))
                for path in set.tier0Cycle() {
                    realCovered.insert(path)
                    if let offset = slot[path] { set.entries[offset].listedOrder = Int64(round) }
                }
            }
            #expect(naiveCovered.count == 64, "the bitten rotation lists 64 directories, for ever")
            #expect(realCovered.count == 5000, "the real one covers the set in one period")
        }

        // MARK: A CLI command is a touch (docs/design/change-detection.md)

        /// A location watched only from a terminal: `sshdrive status <name>`
        /// refreshes the touch and the cadence does not fall to ten minutes.
        ///
        /// The change-detection schedule (docs/design/change-detection.md) is "every 60 s
        /// while the user has touched the domain in the last 10 minutes (a File Provider
        /// request for it that was not a system request, **or a CLI command naming it**),
        /// every 10 min otherwise". The CLI half is not a convenience: a folder is
        /// enumerated **once, ever** (measured on macOS 26.4), so a user who opened the
        /// mount an hour ago produces no further container-enumerator call at all, and a
        /// `readdir`/`lstat` walk of the mount - `ls -R`, a `find`, a shell loop - is
        /// answered from the system's replica and **reaches the extension not at all**.
        /// Someone working the mount from a terminal therefore generates no provider
        /// traffic whatsoever, and a CLI command naming the location is the only signal
        /// there is that anyone is looking.
        ///
        /// Driven through the real command handler, because the rule lives in
        /// `DomainManager.location(named:)` - the one place every user-facing command
        /// resolves through - and poking `noteTouch` would assert nothing about whether
        /// `status` reaches it.
        ///
        /// The suite table calls this "the location's `viewed` reason is refreshed". The
        /// reason itself is armed by our own `enumerateItems` and then kept for the rest of
        /// the session (docs/design/root-set.md), which is asserted here too; what a CLI
        /// command refreshes is the touch, which is the half that would otherwise decay.
        @Test func aCLICommandIsATouch() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let runtime = try await harness.manager.runtime(for: location)
            let detector = try #require(await harness.manager.detector(locationID: location.id))

            // The one enumeration the extension will ever make of this folder.
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let armed = try await runtime.currentRootSet()
            #expect(
                armed.entries.contains { $0.path.isEmpty && $0.reasons.contains(.viewed) },
                "the `viewed` reason is armed from our own enumerateItems")

            // The agent's clock that counts sleep, which is what the touch below is recorded
            // on.
            let now = harness.clock.continuousTime()
            var status = await detector.status(continuousNow: now)
            #expect(status["active"] as? Bool == false, "nothing has touched it yet")
            #expect(status["intervalSeconds"] as? Double == PollSchedule.idleInterval)

            // A system request is deliberately not a touch: a Spotlight pass or the eager
            // download of a pinned subtree would otherwise hold every location at the fast
            // cadence (docs/design/change-detection.md).
            harness.manager.noteDomainTouched(location.id, isSystemRequest: true)
            await harness.settle()
            status = await detector.status(continuousNow: now)
            #expect(status["active"] as? Bool == false, "a system request is not a touch")

            // `sshdrive status nas`, through the command handler the CLI's XPC call lands in.
            let report = try await harness.control("status", ["name": "nas"])
            let rows = try #require(report["locations"] as? [[String: Any]])
            #expect(rows.count == 1)
            #expect(rows.first?["name"] as? String == "nas")

            status = await detector.status(continuousNow: now)
            #expect(status["active"] as? Bool == true, "the CLI command is the touch")
            #expect(
                status["intervalSeconds"] as? Double == PollSchedule.activeInterval,
                "60 s, not ten minutes")

            // The touch is what holds it: eleven minutes later, with no second command,
            // the same detector is back on the idle cadence.
            let later = await detector.status(continuousNow: now + PollSchedule.touchWindow + 60)
            #expect(later["active"] as? Bool == false)
            #expect(later["intervalSeconds"] as? Double == PollSchedule.idleInterval)
            // And the boundary itself is inclusive, so a touch exactly ten minutes old
            // still counts rather than depending on which side of a float a timer landed.
            let boundary = await detector.status(continuousNow: now + PollSchedule.touchWindow)
            #expect(boundary["active"] as? Bool == true)

            // The reason survives all of it: nothing about a terminal session removes the
            // root from the set, and nothing about it adds a second one either.
            let after = try await runtime.currentRootSet()
            #expect(after.entries.contains { $0.path.isEmpty && $0.reasons.contains(.viewed) })

            await harness.manager.dropRuntime(locationID: location.id)
        }

        // MARK: A cycle that eats its interval (docs/design/change-detection.md)

        /// A 56.8 s cycle against a 60 s interval.
        ///
        /// docs/design/change-detection.md: "**A cycle may take at most a third of its own interval**: where the
        /// last one took longer, the interval becomes three times that cycle's duration,
        /// capped at the 30-minute insurance interval, and `sshdrive status` prints the
        /// reason on the watch line. Measured on a real install (2026-09-05): a home
        /// directory whose sweep took 56.8 s against a 60 s interval, so the location swept
        /// without pause and the one spare exec channel was never free for anything else."
        ///
        /// That a sweep can cost that much was measured on the testbed's Debian server (GNU
        /// findutils, 2026-09-04) - the time tests and `-printf` are a `stat` per entry and
        /// that is what a sweep spends - though those numbers are the testbed's and the
        /// 56.8 s is one real install's. Nothing timed is asserted here: the cycle takes
        /// 56.8 s of `VirtualAgentClock`, which is what the agent's own stopwatch reads,
        /// and the run costs milliseconds.
        ///
        /// The `status` sentence is asserted as a sentence. The number alone would pass
        /// against a watch line that never printed it, and a schedule that has silently
        /// tripled itself with nothing on the watch line is the report the measurement was
        /// made to produce.
        @Test func aCycleThatEatsItsInterval() async throws {
            let clock = VirtualAgentClock()
            let harness = try AgentHarness(clock: clock)
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            try await fake.apply(
                .createDirectory(path: try RelativePath(string: "Photos"), mode: 0o755))
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)

            // No exec channel and no `find`: tier 0, which is the cheapest cycle there is
            // and still the one the rule is about.
            let base = clock.continuousTime()
            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: ChangeDetectionLadder.ServerCapabilities(),
                environment: harness.environment)
            #expect(await detector.currentTier() == .poll)

            // The cycle takes 56.8 s. The clock moves inside it, at the first thing the
            // cycle asks the replica for, which is after the detector has started its own
            // stopwatch.
            harness.replica.setOnPendingItems { _ in clock.advance(56.8) }
            _ = await detector.runCycle()
            harness.replica.setOnPendingItems(nil)

            await detector.noteTouch(continuousNow: base)
            var status = await detector.status(continuousNow: base)
            let outcome = try #require(status["lastCycle"] as? [String: Any])
            #expect(
                abs((outcome["seconds"] as? Double ?? 0) - 56.8) < 0.01,
                "the cycle's own duration, on the agent's own clock")
            let interval = try #require(status["intervalSeconds"] as? Double)
            #expect(abs(interval - 170.4) < 0.05, "three times the last cycle")
            #expect(
                interval < PollSchedule.maximumInterval, "170.4 s is under the cap")
            #expect(
                status["intervalNote"] as? String
                    == "the last cycle took 56.8s, so the interval is 170s rather than 60s",
                "`status` says so, in words")

            // And the cap. A cycle of a quarter of an hour would ask for 45 minutes; the
            // insurance interval is the ceiling, so nothing goes unwatched for longer than
            // the pass that exists to catch what everything else missed.
            harness.replica.setOnPendingItems { _ in clock.advance(900) }
            _ = await detector.runCycle()
            harness.replica.setOnPendingItems(nil)
            await detector.noteTouch(continuousNow: base + 200)
            status = await detector.status(continuousNow: base + 200)
            #expect(
                status["intervalSeconds"] as? Double == PollSchedule.insuranceInterval,
                "capped at the 30-minute insurance interval, not 2700 s")
            #expect(
                status["intervalNote"] as? String
                    == "the last cycle took 900.0s, so the interval is 1800s rather than 60s")

            // An ordinary cycle paces nothing at all: three times zero is not an interval,
            // so the schedule is the plain 60 s.
            harness.replica.setOnPendingItems(nil)
            #expect(
                PollSchedule.interval(lastTouch: base, now: base, lastCycleSeconds: 0)
                    == PollSchedule.activeInterval)

            // "a tier-2 cycle that went nowhere paces nothing". At tier 2 an ordinary cycle
            // refreshes the root set, pushes it to the helper's stdin and touches nothing
            // on the wire; its duration is evidence about a local index read and not about
            // the server, so it is not allowed to pace anything. A tier-2 cycle that ran
            // the 30-minute insurance sweep did go to the server and counts like any other.
            #expect(PollSchedule.paces(handledByHelper: false, ranFullSweep: false))
            #expect(PollSchedule.paces(handledByHelper: false, ranFullSweep: true))
            #expect(
                !PollSchedule.paces(handledByHelper: true, ranFullSweep: false),
                "a tier-2 cycle that went nowhere paces nothing")
            #expect(
                PollSchedule.paces(handledByHelper: true, ranFullSweep: true),
                "the insurance sweep at tier 2 is a real cycle")

            await detector.stop()
        }

        // MARK: The mass-deletion guard's thresholds (docs/design/change-detection.md)

        /// Every threshold the mass-deletion guard (docs/design/change-detection.md) names, at its
        /// boundaries, and the schedule that releases what it held.
        ///
        /// "If one diff would remove at least half of a directory's known, non-hidden items
        /// **and at least 20 of them**, or would **empty the root** when the root previously
        /// held anything at all, the missing items are not reported. They are recorded in
        /// `held` with the time first seen missing, stay visible in Finder, and the
        /// directory is re-listed **after 5 minutes and again after 30**. If they are still
        /// missing after the second re-check, the deletions are applied."
        ///
        /// So there are three numbers and they are not interchangeable: an absolute count
        /// of 20, a proportion of a half, and - because the count is a floor - a small
        /// directory that is exempt however completely it empties. A folder of eight files
        /// that the user really did empty is reported at once; the same eight files at the
        /// **location root** are held, because an unmounted share and an emptied root look
        /// identical from a listing and only the root's own emptiness is diagnostic.
        ///
        /// **`Tests/AgentRuntimeTests/GuardScenarios.swift` covers the pending-item half**
        /// (`theGuardHoldsPendingItemsAndTheirAncestors`,
        /// `acceptDeletionsAppliesTheHolds`): a pending local edit is held whatever the
        /// counts say, its ancestors with it, and `accept-deletions` releases them. That
        /// half is covered there and not repeated here; this is the size half. Those tests
        /// also own the fetch of a *bulk*-held item, so the fetch asserted below is of a
        /// **root**-held one - the threshold they never reach. Either way the answer is
        /// `.cannotSynchronize` carrying the `ENOENT` and never `.noSuchItem`:
        /// `.noSuchItem` from `item(for:)` makes the system delete the user's file, and
        /// from `fetchContents` the two differ only in what the reader is told (`ETIMEDOUT`
        /// against `ESTALE`), both reversible (measured on macOS 26.4). The hold exists to
        /// stop a half-applied deletion, so the one error that applies it is the one it
        /// must never send.
        @Test func theMassDeletionGuardsThresholds() async throws {
            // The three numbers, and each boundary from both sides.
            #expect(MassDeletionGuard.minimumCount == 20)
            #expect(MassDeletionGuard.fractionNumerator == 1)
            #expect(MassDeletionGuard.fractionDenominator == 2)
            #expect(MassDeletionGuard.firstRecheck == 300)
            #expect(MassDeletionGuard.secondRecheck == 1800)

            // The count: 20 of 40 holds, 19 of 38 does not - and 19 of 38 satisfies the
            // proportion, so what refuses it is the count and only the count.
            #expect(MassDeletionGuard.holdsInBulk(
                missingCount: 20, knownNonHiddenCount: 40, isLocationRoot: false))
            #expect(!MassDeletionGuard.holdsInBulk(
                missingCount: 19, knownNonHiddenCount: 38, isLocationRoot: false))
            // The proportion: 20 of 41 is under half and is reported; 21 of 41 is not.
            #expect(!MassDeletionGuard.holdsInBulk(
                missingCount: 20, knownNonHiddenCount: 41, isLocationRoot: false))
            #expect(MassDeletionGuard.holdsInBulk(
                missingCount: 21, knownNonHiddenCount: 41, isLocationRoot: false))
            // The floor exempts a small directory however completely it empties.
            #expect(!MassDeletionGuard.holdsInBulk(
                missingCount: 8, knownNonHiddenCount: 8, isLocationRoot: false))
            #expect(!MassDeletionGuard.holdsInBulk(
                missingCount: 19, knownNonHiddenCount: 19, isLocationRoot: false))
            // The root has no floor: emptying it is the vanished-mount shape itself. But a
            // root that held nothing is not "emptied", and a root that lost some of its
            // items falls back to the ordinary counts.
            #expect(MassDeletionGuard.holdsInBulk(
                missingCount: 8, knownNonHiddenCount: 8, isLocationRoot: true))
            #expect(!MassDeletionGuard.holdsInBulk(
                missingCount: 0, knownNonHiddenCount: 0, isLocationRoot: true))
            #expect(!MassDeletionGuard.holdsInBulk(
                missingCount: 7, knownNonHiddenCount: 8, isLocationRoot: true))

            // And the same rules through the index, where the `held` rows are written.
            let clock = VirtualAgentClock()
            let harness = try AgentHarness(clock: clock)
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            try await Self.seed(fake, directory: "Photos", files: 40)
            try await Self.seed(fake, directory: "Work", files: 38)
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in ["Photos", "Work"] {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }

            // 20 of Photos' 40 - held. 19 of Work's 38 - reported, because 19 is under the
            // count even though it is exactly half.
            for index in 0 ..< 20 {
                try await fake.apply(
                    .delete(path: try RelativePath(string: Self.file("Photos", index)), recursive: false))
            }
            for index in 0 ..< 19 {
                try await fake.apply(
                    .delete(path: try RelativePath(string: Self.file("Work", index)), recursive: false))
            }

            let first = clock.now()
            var application = await runtime.runPollCycle(fullSweep: true, now: first)
            #expect(application.held == 20, "the 20 of Photos")
            #expect(application.deleted == 19, "the 19 of Work, under the count floor")

            var held = try await runtime.heldReport()
            #expect(held.count == 20)
            let row = try #require(held.first)
            #expect(
                row["reason"] as? String == "20 deletions held in Photos",
                "the `held` row carries the reason `status` prints")
            #expect(row["checks"] as? Int64 == 0, "no re-check has run yet")
            #expect(row["firstMissing"] as? Double == first)
            #expect(
                row["recheckAt"] as? Double == first + MassDeletionGuard.firstRecheck,
                "re-listed after 5 minutes")
            #expect(held.allSatisfy { ($0["directory"] as? String) == "Photos" })

            // The first re-check, at five minutes. Still missing, so still held - and the
            // next one is booked for 30 minutes after they first went, not after this one.
            clock.advance(MassDeletionGuard.firstRecheck)
            application = await runtime.recheckHeldDeletions()
            #expect(application.deleted == 0, "one re-check is not two")
            held = try await runtime.heldReport()
            #expect(held.count == 20)
            let rechecked = try #require(held.first)
            #expect(rechecked["checks"] as? Int64 == 1)
            #expect(
                rechecked["recheckAt"] as? Double == first + MassDeletionGuard.secondRecheck,
                "and again after 30")
            #expect(rechecked["firstMissing"] as? Double == first, "measured from the first absence")

            // A re-check that is not due yet does nothing at all.
            clock.advance(60)
            application = await runtime.recheckHeldDeletions()
            #expect(application.listedDirectories == 0, "nothing is due, nothing is listed")
            #expect(try await runtime.heldReport().count == 20)

            // The second, at thirty minutes: still missing, so the deletions are applied.
            clock.advance(MassDeletionGuard.secondRecheck - MassDeletionGuard.firstRecheck - 60)
            #expect(clock.now() == first + MassDeletionGuard.secondRecheck)
            application = await runtime.recheckHeldDeletions()
            #expect(application.deleted == 20, "a directory that stays empty was emptied")
            #expect(try await runtime.heldReport().isEmpty)
            await #expect(throws: (any Error).self) {
                _ = try await runtime.identifier(forPath: Self.file("Photos", 0))
            }

            // `accept-deletions` applies a bulk hold now, without waiting for either
            // re-check. Photos holds 20 rows; all 20 go.
            for index in 20 ..< 40 {
                try await fake.apply(
                    .delete(path: try RelativePath(string: Self.file("Photos", index)), recursive: false))
            }
            application = await runtime.runPollCycle(fullSweep: true, now: clock.now())
            #expect(application.held == 20, "20 of 20 is the whole directory and over the floor")
            #expect(try await runtime.acceptDeletions(pathString: nil) == 20)
            #expect(try await runtime.heldReport().isEmpty, "the rows are released")

            // The root's own rule, on a location of its own, and the error a held item
            // answers a fetch with.
            let vault = try await harness.addLocation(nickname: "vault", backend: .fake)
            let vaultServer = FakeTransport(root: "/srv/vault")
            for index in 0 ..< 5 {
                try await vaultServer.apply(
                    .createFile(
                        path: try RelativePath(string: "note-\(index).txt"),
                        contents: Data("n".utf8), mode: 0o644))
            }
            let vaultRuntime = try harness.makeRuntime(location: vault, transport: vaultServer)
            try await vaultRuntime.start()
            _ = try await vaultRuntime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let (noteIdentifier, _) = try await vaultRuntime.identifier(forPath: "note-0.txt")
            for index in 0 ..< 5 {
                try await vaultServer.apply(
                    .delete(path: try RelativePath(string: "note-\(index).txt"), recursive: false))
            }
            let emptied = await vaultRuntime.runPollCycle(fullSweep: true, now: clock.now())
            #expect(emptied.held == 5, "the root emptied, with no floor to clear")
            #expect(emptied.deleted == 0)
            let vaultHeld = try await vaultRuntime.heldReport()
            #expect(
                vaultHeld.first?["reason"] as? String == "5 deletions held in the location root")
            #expect(vaultHeld.allSatisfy { ($0["checks"] as? Int64) == 0 })

            let destination = harness.container.appendingPathComponent("held-fetch.tmp")
            _ = FileManager.default.createFile(atPath: destination.path, contents: nil)
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            do {
                _ = try await vaultRuntime.fetchContents(
                    identifier: noteIdentifier, into: handle, transferID: "held-fetch",
                    kind: .foreground)
                Issue.record("a held item must not fetch")
            } catch {
                #expect(
                    (error as NSError).code == SSHDriveAgentError.cannotSynchronize.rawValue,
                    "`.cannotSynchronize`, never `.noSuchItem`")
            }
        }

        /// Bite-proof for `theMassDeletionGuardsThresholds`: a threshold read as a
        /// proportion where it is a count.
        ///
        /// "At least half of a directory's known, non-hidden items **and** at least 20 of
        /// them" is two tests, and dropping the count is the easy half to lose: the
        /// proportion alone still reads as "an implausibly large deletion" and still holds
        /// every case the guard was written for. What it also holds is every ordinary
        /// emptying of a small folder - a user who deletes both files in a two-file
        /// directory waits 35 minutes to see it - which is the cost the floor in
        /// docs/design/root-set.md exists to avoid. The bitten rule is run here against
        /// the same diffs.
        @Test func biteProofTheCountReadAsAProportion() throws {
            /// The guard with the count dropped: half of the directory and nothing else.
            func proportionOnly(missing: Int, known: Int) -> Bool {
                missing * MassDeletionGuard.fractionDenominator
                    >= known * MassDeletionGuard.fractionNumerator
            }

            // Every ordinary small emptying the real guard reports at once.
            for (missing, known) in [(2, 2), (1, 2), (8, 8), (19, 38), (10, 12)] {
                #expect(
                    proportionOnly(missing: missing, known: known),
                    "the bitten rule holds \(missing) of \(known)")
                #expect(
                    !MassDeletionGuard.holdsInBulk(
                        missingCount: missing, knownNonHiddenCount: known, isLocationRoot: false),
                    "the count floor reports \(missing) of \(known) at once")
            }
            // And the case both agree on, so the bite-proof is about the floor and not
            // about the guard having been turned off.
            #expect(proportionOnly(missing: 30, known: 40))
            #expect(MassDeletionGuard.holdsInBulk(
                missingCount: 30, knownNonHiddenCount: 40, isLocationRoot: false))
        }

        // MARK: A pinned item is watched through its parent (docs/design/root-set.md)

        /// A pinned file is never a root, and a pinned directory's own name is watched
        /// in the directory it sits in.
        ///
        /// docs/design/root-set.md: "Every root is a directory: a `readdir`, a `find
        /// -maxdepth 1` and an inotify watch are things done to a directory. A pinned file
        /// is never a root." A file taken for a root is `readdir`ed by every tier 0 cycle -
        /// a refusal, an error line and a `modified` anchor for nothing, each time - and the
        /// helper puts no watch on it at all. A pinned directory's recursive watch starts
        /// inside it, so its own deletion is only an absence in its parent's listing.
        ///
        /// This is tier 0 and `debug roots`. The sweep and the helper take the same set
        /// through `RootSet.sweepRoots`, and `DetectionResilienceScenarios` runs both
        /// against the fake host.
        @Test func aPinnedItemIsWatchedThroughItsParent() async throws {
            let harness = try AgentHarness()
            let (id, runtime) = try await EvictionAndPinScenarios.pinnedTree(harness)
            let file = "Documents/Reports/report-000.txt"
            _ = try await harness.control("pin", ["name": "nas", "path": file])
            _ = try await harness.control("pin", ["name": "nas", "path": "Media/Photos"])

            // `debug roots` says why each root is there and how the sweep and the helper
            // take it.
            let report = try await harness.control("debug.roots", ["name": "nas"])
            var roots: [String: [String: Any]] = [:]
            for root in report["roots"] as? [[String: Any]] ?? [] {
                roots[root["path"] as? String ?? ""] = root
            }
            #expect(roots[file] == nil, "a pinned file is never a root")
            #expect(roots["Documents/Reports"]?["reasons"] as? [String] == ["holdsPin"])
            #expect(roots["Documents/Reports"]?["watch"] as? String == "shallow")
            #expect(roots["Media/Photos"]?["reasons"] as? [String] == ["pinned"])
            #expect(roots["Media/Photos"]?["watch"] as? String == "recursive")
            #expect(
                roots["Media"]?["reasons"] as? [String] == ["holdsPin"],
                "the pinned directory's own name is in its parent's listing")
            #expect(roots["Media"]?["watch"] as? String == "shallow")

            // The first cycle lists what the pins did not. After it, every cycle reads
            // every root and finds nothing: no error and no anchor.
            _ = await runtime.runPollCycle(fullSweep: true)
            let quiet = try await runtime.currentSequence()
            for _ in 0 ..< 2 {
                let idle = await runtime.runPollCycle(fullSweep: false)
                #expect(idle.isEmpty && idle.errors.isEmpty, "an idle cycle: \(idle.errors)")
            }
            #expect(
                try await runtime.currentSequence() == quiet,
                "no anchor while nothing changed")

            // An edit on the server reaches the file's row through its directory's listing.
            let edited = Data("edited on the server\n".utf8)
            _ = try await runtime.applyFakeMutation(
                .write(path: try RelativePath(string: file), contents: edited))
            let editCycle = await runtime.runPollCycle(fullSweep: false)
            #expect(editCycle.changed == 1 && editCycle.errors.isEmpty)
            let (_, editedRow) = try await runtime.identifier(forPath: file)
            #expect(editedRow.size == Int64(edited.count), "the pinned file's edit is seen")
            #expect(editedRow.pinState == 1)

            // The pinned directory is deleted on the server. `Media`'s listing sees it go,
            // and the deletion takes the marker and, with it, both roots.
            _ = try await runtime.applyFakeMutation(
                .delete(path: try RelativePath(string: "Media/Photos"), recursive: true))
            let photos = await runtime.runPollCycle(fullSweep: false)
            #expect(photos.deleted == 2, "the directory and the file in it")
            #expect(photos.errors.isEmpty)
            var set = try await runtime.currentRootSet()
            #expect(
                set.entries.map { String(decoding: $0.path, as: UTF8.self) }
                    == ["", "Documents/Reports"],
                "neither root outlives the pin")

            // And the pinned file.
            _ = try await runtime.applyFakeMutation(
                .delete(path: try RelativePath(string: file), recursive: false))
            let fileCycle = await runtime.runPollCycle(fullSweep: false)
            #expect(fileCycle.deleted == 1 && fileCycle.errors.isEmpty)
            #expect(try await runtime.pinMarkers().pinRoots.isEmpty)
            set = try await runtime.currentRootSet()
            #expect(set.entries.map(\.path) == [Data()], "the `viewed` root is all that is left")

            // Nothing lists what is gone.
            let after = try await runtime.currentSequence()
            let idle = await runtime.runPollCycle(fullSweep: false)
            #expect(idle.isEmpty && idle.errors.isEmpty)
            #expect(idle.listedDirectories == 1, "the location root and nothing else")
            #expect(try await runtime.currentSequence() == after)

            await harness.manager.dropRuntime(locationID: id)
        }

        // MARK: A root that has gone is read through its parent

        /// A root the server no longer has is listed through the nearest ancestor it
        /// does have.
        ///
        /// A deletion is only visible as an absence in the listing of the directory it was
        /// in, and the parent of a `viewed` or `materialized` root need not be a root
        /// itself. Listed only as itself, a root that has gone fails every cycle and every
        /// catch-up sweep, and its row outlives it.
        @Test func aGoneRootIsReadThroughItsNearestAncestor() async throws {
            let harness = try AgentHarness()
            let (id, runtime) = try await EvictionAndPinScenarios.pinnedTree(harness)
            func stored() async throws -> [String] {
                try await runtime.dumpRoots().map { String(decoding: $0.path, as: UTF8.self) }
            }

            // `Documents/Reports` opened in Finder; `Documents` never was.
            _ = try await runtime.materializeAncestors(
                of: try RelativePath(string: "Documents/Reports/report-000.txt"))
            let (reports, _) = try await runtime.identifier(forPath: "Documents/Reports")
            _ = try await runtime.enumerateItems(container: reports, pageToken: nil)
            var roots = try await stored()
            #expect(roots.contains("Documents/Reports") && !roots.contains("Documents"))

            // Tier 0: gone on the server, it is read through `Documents`.
            _ = try await runtime.applyFakeMutation(
                .delete(path: try RelativePath(string: "Documents/Reports"), recursive: true))
            let cycle = await runtime.runPollCycle(fullSweep: false)
            #expect(cycle.deleted == 3, "the directory and its two files")
            #expect(cycle.errors.isEmpty)
            roots = try await stored()
            #expect(!roots.contains("Documents/Reports"), "its `viewed` row went with it")
            let idle = await runtime.runPollCycle(fullSweep: false)
            #expect(idle.isEmpty && idle.errors.isEmpty)
            #expect(idle.listedDirectories == 1, "the location root and nothing else")

            // The catch-up sweep: `Media/Photos` opened in Finder and then gone, and
            // `Documents/Latest` opened with a file added since. The pass reads the first
            // through `Media` and goes on to the second, which sorts after it.
            _ = try await runtime.materializeAncestors(
                of: try RelativePath(string: "Media/Photos/p1.jpg"))
            let (photos, _) = try await runtime.identifier(forPath: "Media/Photos")
            _ = try await runtime.enumerateItems(container: photos, pageToken: nil)
            _ = try await runtime.applyFakeMutation(
                .createDirectory(path: try RelativePath(string: "Documents/Latest"), mode: 0o755))
            _ = try await runtime.materializeAncestors(
                of: try RelativePath(string: "Documents/Latest"))
            let (latest, _) = try await runtime.identifier(forPath: "Documents/Latest")
            _ = try await runtime.enumerateItems(container: latest, pageToken: nil)
            _ = try await runtime.applyFakeMutation(
                .createFile(
                    path: try RelativePath(string: "Documents/Latest/new.txt"),
                    contents: Data("new".utf8), mode: 0o644))

            await runtime.setCatchUpSweep(enabled: true)
            let changes = try await runtime.applyFakeMutation(
                .delete(path: try RelativePath(string: "Media/Photos"), recursive: true))
            #expect(changes == 3, "Photos and its file, and the new file after them")
            #expect((try? await runtime.identifier(forPath: "Media/Photos")) == nil)
            #expect((try? await runtime.identifier(forPath: "Documents/Latest/new.txt")) != nil)
            roots = try await stored()
            #expect(!roots.contains("Media/Photos"))

            await harness.manager.dropRuntime(locationID: id)
        }

        /// A stored root whose path has no directory row leaves the set at the next refresh,
        /// which every cycle starts with.
        ///
        /// An index written by 0.1.17 or earlier can hold a root whose row was deleted
        /// without it. Nothing else would remove it: with no row there is nothing to list,
        /// so every sweep would ask the server about it and be told it has gone. The roots
        /// whose rows are there stay.
        @Test func aStoredRootWithNoRowIsDropped() async throws {
            let harness = try AgentHarness()
            let (id, runtime) = try await EvictionAndPinScenarios.pinnedTree(harness)
            _ = try await runtime.materializeAncestors(
                of: try RelativePath(string: "Documents/Reports/report-000.txt"))
            let (reports, _) = try await runtime.identifier(forPath: "Documents/Reports")
            _ = try await runtime.enumerateItems(container: reports, pageToken: nil)
            do {
                let index = try harness.indexWriter(locationID: id)
                try index.addRoot(path: Data("Archive/2024".utf8), reason: "viewed")
                try index.addRoot(path: Data("Archive/2025".utf8), reason: "materialized")
            }
            let planted = try await runtime.currentRootSet().sweepRoots().shallow
            #expect(planted.contains(Data("Archive/2024".utf8)), "a sweep would ask about it")

            _ = try await runtime.refreshRootSet(materializedIdentifiers: nil)
            let left = Set(try await runtime.dumpRoots().map { String(decoding: $0.path, as: UTF8.self) })
            #expect(left == ["", "Documents/Reports"])

            await harness.manager.dropRuntime(locationID: id)
        }

        /// A watched folder the server replaced with a link, seen first by the listing of
        /// the directory it is in. The item becomes the link, what was in the folder goes,
        /// and the path leaves the root set, as when the folder's own listing finds it.
        @Test func aWatchedFolderReplacedByALinkLeavesNothingBehind() async throws {
            let harness = try AgentHarness()
            let (id, runtime) = try await EvictionAndPinScenarios.pinnedTree(harness)
            let folder = try RelativePath(string: "Documents/Reports")
            _ = try await runtime.materializeAncestors(
                of: try RelativePath(string: "Documents/Reports/report-000.txt"))
            let (reports, _) = try await runtime.identifier(forPath: "Documents/Reports")
            _ = try await runtime.enumerateItems(container: reports, pageToken: nil)

            _ = try await runtime.applyFakeMutation(.delete(path: folder, recursive: true))
            _ = try await runtime.applyFakeMutation(
                .createSymlink(path: folder, target: "../Media"))
            let result = await runtime.listOne(Data("Documents".utf8))
            #expect(result.failure == nil, "\(result.failure ?? "")")
            #expect(result.deleted.count == 2, "the two files that were in it")

            let (identifier, row) = try await runtime.identifier(forPath: "Documents/Reports")
            #expect(identifier == reports && row.type == "symlink")
            let beneath = try await runtime.dumpIndex()
                .filter { $0.path.starts(with: Data("Documents/Reports/".utf8)) }
            #expect(beneath.isEmpty, "\(beneath.count) row(s) outlived the folder")
            #expect(
                !(try await runtime.dumpRoots()).contains { $0.path == folder.bytes },
                "there is no directory there to watch")

            await harness.manager.dropRuntime(locationID: id)
        }

        // MARK: A `viewed` root survives an agent restart (docs/design/root-set.md)

        /// A directory the extension enumerated is still a root after an agent restart,
        /// the new agent's cycles list it, and the cap still evicts the least recently
        /// enumerated, whichever side of the restart the enumeration was on.
        ///
        /// docs/design/root-set.md: the system enumerates a folder once, ever, and a
        /// restart brings no second enumeration, so `viewed` is kept in the `roots` table
        /// across restarts. A set cleared on a restart would never refill, and a folder
        /// with nothing downloaded or pinned in it would not be listed again: a file added
        /// to it on the server would not reach Finder.
        @Test func aViewedRootSurvivesAnAgentRestart() async throws {
            let harness = try AgentHarness()
            let server = FakeTransport(root: "/srv/fake")
            let browse = (0 ..< RootSet.viewedCap).map { String(format: "Browse/d%03d", $0) }
            for directory in ["Projects", "Projects/active", "Browse"] + browse {
                try await server.apply(
                    .createDirectory(path: try RelativePath(string: directory), mode: 0o755))
            }
            try await Self.create("Projects/active/plan.txt", on: server)
            let location = try await harness.addLocation(
                nickname: "nas", backend: .sftp, remotePath: server.root)
            harness.launcher.transportFactory = { _ in server }

            // The first agent. Finder opens the mount and goes down to `Projects/active`;
            // nothing is downloaded and nothing is pinned.
            var enumerated: [String: Double] = [:]
            do {
                let runtime = try await harness.manager.runtime(for: location)
                let detector = try #require(
                    await harness.manager.detector(locationID: location.id))
                await harness.settle { (await detector.status()["cycles"] as? Int ?? 0) >= 1 }
                await harness.quiesceConnects()
                _ = try await runtime.enumerateItems(
                    container: IndexWriter.rootIdentifier, pageToken: nil)
                for directory in ["Projects", "Projects/active"] {
                    let (identifier, _) = try await runtime.identifier(forPath: directory)
                    _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
                }
                enumerated = try await Self.viewedRows(runtime)
                #expect(Set(enumerated.keys) == ["", "Projects", "Projects/active"])
            }

            // The agent stops, and a file is added on the server while none is running.
            _ = await harness.manager.shutdownAll()
            try await Self.create("Projects/active/while-down.txt", on: server)

            // A new agent over the same group container and index. Nothing enumerates.
            let manager = DomainManager(environment: harness.environment)
            let runtime = try await manager.runtime(for: location)
            let detector = try #require(await manager.detector(locationID: location.id))
            await harness.settle { (await detector.status()["cycles"] as? Int ?? 0) >= 1 }
            await harness.quiesceConnects()
            await detector.stop()
            let first = await detector.status()
            #expect(
                (first["lastCycle"] as? [String: Any])?["errors"] == nil,
                "\(first["lastCycle"] ?? "no cycle")")
            #expect(
                try await Self.viewedRows(runtime) == enumerated,
                "the rows survive, with the times they were enumerated at")
            #expect(
                Set(try await runtime.currentRootSet().sweepRoots().shallow)
                    == Set(["", "Projects", "Projects/active"].map { Data($0.utf8) }))
            #expect(
                (try? await runtime.identifier(forPath: "Projects/active/while-down.txt")) != nil,
                "the new agent's first cycle lists the folder and finds the file")

            // An ordinary cycle lists it too.
            try await Self.create("Projects/active/after-restart.txt", on: server)
            let cycle = await detector.runCycle()
            #expect(cycle.changed == 1 && cycle.errors.isEmpty, "\(cycle.errors)")
            #expect(
                (try? await runtime.identifier(forPath: "Projects/active/after-restart.txt"))
                    != nil)

            // `Browse` and its 256 directories opened, then `Projects` again: 260 rows. The
            // cycle's refresh applies the cap, which takes the four least recently
            // enumerated: the location root and `Projects/active` from before the restart,
            // then `Browse` and `Browse/d000`. `Projects` stays, its second enumeration
            // being the newest of all.
            for directory in ["Browse"] + browse + ["Projects"] {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }
            #expect(try await Self.viewedRows(runtime).count == RootSet.viewedCap + 4)
            let capped = await detector.runCycle()
            #expect(capped.errors.isEmpty, "\(capped.errors)")
            let kept = try await Self.viewedRows(runtime)
            let evicted = Set(["", "Projects", "Projects/active", "Browse"] + browse)
                .subtracting(kept.keys).sorted()
            #expect(
                evicted == ["", "Browse", "Browse/d000", "Projects/active"],
                "the least recently enumerated go, across the restart")
            #expect(kept.count == RootSet.viewedCap)

            _ = await manager.shutdownAll()
        }

        /// A full sweep names every reason asked for since the last one.
        ///
        /// A reconnect, a returning network path, a wake, a fresh anchor and the helper
        /// each ask for a full sweep, and several often ask before one cycle runs: a wake
        /// brings a network change and a reconnect with it. The cycle that answers them
        /// names them all on `status`'s last-cycle line, in the order they asked and each
        /// once, and forgets them once it has taken them. One asked for while a cycle is
        /// listing is left for the next cycle, because that listing may have run before
        /// whatever the request is about.
        @Test func aFullSweepNamesEveryReasonAskedFor() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            try await Self.seed(fake, directory: "Docs", files: 3)
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: ChangeDetectionLadder.ServerCapabilities(),
                environment: harness.environment)

            /// The last cycle's reasons as `status` has them, or nil for an ordinary
            /// cycle.
            func reasons() async -> [String]? {
                let last = await detector.status()["lastCycle"] as? [String: Any] ?? [:]
                guard last["full"] as? Bool == true else {
                    #expect(last["reason"] as? String == "cycle")
                    return nil
                }
                return (last["reason"] as? String ?? "").components(separatedBy: "; ")
            }

            await detector.runCycle()
            #expect(await reasons() == ["first cycle"])
            await detector.runCycle()
            #expect(await reasons() == nil, "taken by the cycle that answered them")

            await detector.requestFullSweep(reason: "network up")
            await detector.requestFullSweep(reason: "reconnect")
            await detector.requestFullSweep(reason: "network up")
            await detector.runCycle()
            #expect(await reasons() == ["network up", "reconnect"], "in order, each once")
            await detector.runCycle()
            #expect(await reasons() == nil)

            // A reconnect while the cycle is listing.
            await fake.setOnReaddir { _ in
                await detector.requestFullSweep(reason: "reconnect")
            }
            await detector.runCycle()
            await fake.setOnReaddir(nil)
            #expect(await reasons() == nil, "that cycle was not asked before it listed")
            await detector.runCycle()
            #expect(await reasons() == ["reconnect"], "the next one answers it")

            // A sweep asked for by hand is one more reason, and the insurance pass is the
            // reason only when nothing else asked.
            await detector.requestFullSweep(reason: "working-set anchor expired")
            await detector.runCycle(forceFull: true)
            #expect(
                await reasons()
                    == ["working-set anchor expired", ChangeDetector.forcedSweepReason])
            harness.clock.advance(PollSchedule.insuranceInterval)
            await detector.runCycle()
            #expect(await reasons() == ["30-minute insurance sweep"])
        }

        /// A full sweep asked for while a cycle lists runs as soon as that cycle ends.
        ///
        /// The cycle took its requests before it listed, so a reconnect that arrives while
        /// it lists is the next cycle's (`aFullSweepNamesEveryReasonAskedFor`). The loop
        /// is asleep for the rest of its minute, or its ten, and the clock does not move
        /// here: the next cycle runs all the same, and it is the full sweep the reconnect
        /// asked for.
        @Test func aFullSweepAskedForWhileACycleListsRunsAsSoonAsItEnds() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            try await Self.seed(fake, directory: "Docs", files: 3)
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: ChangeDetectionLadder.ServerCapabilities(),
                environment: harness.environment)
            func cycles() async -> Int { await detector.status()["cycles"] as? Int ?? 0 }
            func lastReason() async -> String? {
                (await detector.status()["lastCycle"] as? [String: Any])?["reason"] as? String
            }

            /// True the first time it is asked, and never again.
            final class Once: @unchecked Sendable {
                private let lock = NSLock()
                private var taken = false
                func take() -> Bool {
                    lock.withLock {
                        defer { taken = true }
                        return !taken
                    }
                }
            }

            // The loop runs its first cycle, the full sweep a detector starts with, and sleeps.
            await detector.start()
            let clock = harness.clock
            await harness.settle {
                (await detector.status()["cycles"] as? Int ?? 0) == 1 && clock.sleeperCount > 0
            }
            #expect(await cycles() == 1)
            #expect(await lastReason() == "first cycle")

            // A cycle run on demand, and a reconnect while it lists.
            let once = Once()
            await fake.setOnReaddir { _ in
                guard once.take() else { return }
                await detector.requestFullSweep(reason: "reconnect")
            }
            await detector.runCycle()
            #expect(!once.take(), "the reconnect came while the cycle listed")
            await harness.settle { (await detector.status()["cycles"] as? Int ?? 0) == 3 }
            #expect(await cycles() == 3, "the next cycle ran with the clock where it was")
            #expect(
                await lastReason() == "reconnect", "the full sweep the reconnect asked for")
            await detector.stop()
        }

        /// A directory the catch-up sweep cannot list costs that directory alone, and a
        /// lost connection ends the sweep where it was lost.
        ///
        /// The catch-up sweep lists every root at once when the extension hands out a
        /// fresh working-set anchor. A directory the account may not read fails its own
        /// listing and nothing else: the sweep logs it and lists the rest. A listing that
        /// finds the connection gone ends the sweep, which asks the server nothing more,
        /// since every listing after it would fail the same way. Either way the sweep
        /// answers with the changes it made, so the caller signals the working set for
        /// them, and the full sweep after the reconnect lists what it did not reach.
        @Test func aCatchUpSweepGoesOnPastADirectoryItCannotList() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let directories = ["a", "bb", "ccc"]
            for directory in directories {
                try await Self.seed(fake, directory: directory, files: 1)
            }
            let server = PathRecordingTransport(fake)
            let runtime = try harness.makeRuntime(location: location, transport: server)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in directories {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }
            func indexed(_ path: String) async -> Bool {
                (try? await runtime.identifier(forPath: path)) != nil
            }
            let capture = LogCapture()
            capture.install()
            defer { capture.uninstall() }

            // `bb` may not be read. The sweep lists the location root and then the three
            // directories, shortest first.
            for directory in directories {
                try await Self.create("\(directory)/one.txt", on: fake)
            }
            await server.refuseListing(of: "bb", with: .permissionDenied)
            await server.forget()
            let changes = try await runtime.runCatchUpSweep()
            #expect(changes == 2, "a/one.txt and ccc/one.txt")
            #expect(await indexed("a/one.txt"))
            #expect(await indexed("ccc/one.txt"), "the sweep went on past bb")
            #expect(!(await indexed("bb/one.txt")))
            #expect(await server.listed == ["", "a", "bb", "ccc"])

            // The connection goes at `bb`'s listing: `a` is in, and nothing is asked after.
            for directory in directories {
                try await Self.create("\(directory)/two.txt", on: fake)
            }
            await server.refuseListing(of: "bb", with: .connectionLost)
            await server.forget()
            let partial = try await runtime.runCatchUpSweep()
            #expect(partial == 1, "a/two.txt, found before the connection went")
            #expect(await indexed("a/two.txt"))
            #expect(!(await indexed("ccc/two.txt")))
            let listed = await server.listed
            let asked = await server.paths
            #expect(listed == ["", "a", "bb"], "\(listed)")
            #expect(asked.last == "bb", "\(asked)")

            // The connection is back, and the full sweep the reconnect asks for lists the
            // rest. `bb` is still unreadable, and still costs nothing else.
            await server.reconnect()
            await server.refuseListing(of: "bb", with: .permissionDenied)
            _ = await runtime.runPollCycle(fullSweep: true)
            #expect(await indexed("ccc/two.txt"))
            #expect(!(await indexed("bb/two.txt")))

            // On Darwin `Log.*` is `os.Logger`, whose lines never reach a capture
            // (`Logging/LogCapture.swift`), so this half is the Linux build's.
            #if !canImport(os)
                let lines = capture.messages(category: Log.Category.agent)
                #expect(lines.contains { $0.contains("catch-up sweep could not list bb") })
                #expect(
                    lines.contains {
                        $0.contains("catch-up sweep stopped at bb with 1 of 4 directories left")
                    }, "\(lines.filter { $0.contains("catch-up") })")
            #endif
        }

        // MARK: `stop()` ends the loop wherever it finds it

        /// `stop()` returns once the loop has ended, wherever in the loop it lands. The
        /// loop checks for cancellation, and then reads the schedule and starts its sleep
        /// in one turn on the actor, and a `stop()` can run between the two. The sleep the
        /// loop then reaches must not start: it is a task of its own, so that `nudge()` can
        /// end it without ending the loop, and a sleep started after `stop()` would hold it
        /// for the rest of the interval - up to a minute in the agent, with `DomainManager`
        /// waiting on it, and for ever on the driven clock. Each round stops a fresh loop a
        /// different number of scheduler turns after starting it, which walks `stop()`
        /// across the loop's first turns, the gap between them included.
        @Test func stopEndsTheLoopWhereverItLands() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let runtime = try harness.makeRuntime(
                location: location, transport: FakeTransport(root: "/srv/fake"))
            try await runtime.start()

            /// Set once `stop()` has returned.
            final class Stopped: @unchecked Sendable {
                private let lock = NSLock()
                private var stopped = false
                var value: Bool { lock.withLock { stopped } }
                func set() { lock.withLock { stopped = true } }
            }

            for round in 0 ..< 1200 {
                let detector = ChangeDetector(
                    locationID: location.id, runtime: runtime, location: location,
                    capabilities: ChangeDetectionLadder.ServerCapabilities(),
                    environment: harness.environment)
                // Paused, the loop runs no cycle: it reads the schedule and sleeps.
                await detector.setPaused(true)
                await detector.start()
                for _ in 0 ..< round % 60 { await Task.yield() }
                let stopped = Stopped()
                let stopping = Task {
                    await detector.stop()
                    stopped.set()
                }
                await harness.settle(timeoutSeconds: 5) { stopped.value }
                #expect(stopped.value, "round \(round): stop() is waiting for a sleep")
                guard stopped.value else {
                    stopping.cancel()
                    break
                }
            }
        }

        // MARK: The catch-up sweep lists a pinned tree as tier 0 does

        /// The catch-up sweep lists every known directory under a pinned one, as a full
        /// tier 0 cycle does, and nothing the pin excludes.
        ///
        /// The root set holds a pinned directory and not the directories beneath it: those
        /// are its recursive watch's, which at tier 0 is a `readdir` of every directory the
        /// index knows under the pin root, excluded subtrees skipped
        /// (docs/design/root-set.md). A catch-up sweep that listed the root set alone would
        /// read the pinned directory and nothing below it, and a change deep in the pinned
        /// tree would wait for the detector's full sweep.
        @Test func theCatchUpSweepListsAPinnedTreeAsTier0Does() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            for directory in ["a", "a/b", "a/b/c", "a/x", "a/x/y"] {
                try await fake.apply(
                    .createDirectory(path: try RelativePath(string: directory), mode: 0o755))
            }
            let server = PathRecordingTransport(fake)
            let runtime = try harness.makeRuntime(location: location, transport: server)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            func indexed(_ path: String) async -> Bool {
                (try? await runtime.identifier(forPath: path)) != nil
            }

            // `a` is pinned. Full tier 0 cycles walk the pinned tree a level at a time, so
            // after three every directory in it has a row, and none of them is a root.
            _ = try await runtime.applyPin(pathString: "a", request: .keep)
            for _ in 0 ..< 3 { _ = await runtime.runPollCycle(fullSweep: true) }
            #expect(await indexed("a/b/c"))
            #expect(await indexed("a/x/y"))
            let roots = try await runtime.currentRootSet().entries.map {
                String(decoding: $0.path, as: UTF8.self)
            }
            #expect(roots == ["", "a"], "the pin root alone: \(roots)")

            // `a/x` is excluded from the pin, and both trees change on the server.
            _ = try await runtime.applyPin(pathString: "a/x", request: .dontKeep)
            try await Self.create("a/b/c/one.txt", on: fake)
            try await Self.create("a/x/y/one.txt", on: fake)
            await server.forget()
            let changes = try await runtime.runCatchUpSweep()
            #expect(changes == 1, "a/b/c/one.txt")
            #expect(await indexed("a/b/c/one.txt"), "found three levels into the pin")
            #expect(!(await indexed("a/x/y/one.txt")), "the exclusion is not listed")
            let catchUp = await server.listed
            #expect(catchUp == ["", "a", "a/b", "a/b/c"], "\(catchUp)")
            #expect(
                !(await server.paths).contains { $0.hasPrefix("a/x") },
                "nothing under the exclusion is read")

            // A full tier 0 cycle lists the same directories, in the same order.
            await server.forget()
            _ = await runtime.runPollCycle(fullSweep: true)
            #expect(await server.listed == catchUp, "what a full cycle lists")
        }

        // MARK: A cycle reports what it could not list

        /// A cycle says what it could not list, and the outcome `status` prints keeps the
        /// first three of its errors and counts the rest.
        ///
        /// A listing that fails costs that directory alone and the cycle lists the rest,
        /// so a cycle can finish with a directory nobody has looked at. A failure that is
        /// the directory's own is kept for it until it lists; one the connection caused is
        /// one of the cycle's errors, which `status` prints under the last cycle line
        /// (docs/design/cli.md), and leaves a kept error as it was. So is a listing the
        /// mass-deletion guard's re-check could not make, since that is what keeps
        /// deletions held. A connection that goes in the middle of a cycle fails every
        /// listing after it, so the outcome carries a few errors and a count, not one line
        /// per directory, and a directory that failed is not counted as listed.
        @Test func aCycleReportsWhatItCouldNotList() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let directories = ["a", "bb", "ccc", "dddd", "eeeee", "Photos"]
            for directory in directories {
                try await Self.seed(fake, directory: directory, files: directory == "Photos" ? 40 : 1)
            }
            let server = PathRecordingTransport(fake)
            let runtime = try harness.makeRuntime(location: location, transport: server)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in directories {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }
            // Tier 0: every `viewed` root is listed every cycle, shortest path first.
            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: ChangeDetectionLadder.ServerCapabilities(),
                environment: harness.environment)
            func lastCycle() async -> [String: Any] {
                await detector.status()["lastCycle"] as? [String: Any] ?? [:]
            }

            func kept() async -> [String] {
                await runtime.listingErrors().map {
                    "\(String(decoding: $0.path, as: UTF8.self)): \($0.error)"
                }
            }

            // `bb` may not be read. The cycle lists the other six, and the failure is
            // `bb`'s own, kept for it rather than counted among the cycle's errors.
            await server.refuseListing(of: "bb", with: .permissionDenied)
            var application = await detector.runCycle(forceFull: true)
            #expect(application.errors.isEmpty, "\(application.errors)")
            #expect(application.listedDirectories == 6, "the root and five directories")
            #expect(
                await kept() == ["bb: Permission denied."],
                "the refusal is kept as the listing error of `bb` itself")
            var last = await lastCycle()
            #expect(last["errors"] == nil && last["errorCount"] == nil, "\(last)")

            // Readable again: the listing takes the kept error away, and a cycle that met
            // nothing carries no errors at all.
            await server.refuseListing(of: "bb", with: nil)
            application = await detector.runCycle(forceFull: true)
            #expect(application.errors.isEmpty, "\(application.errors)")
            let afterwards = await kept()
            #expect(afterwards.isEmpty, "\(afterwards)")
            last = await lastCycle()
            #expect(last["errors"] == nil && last["errorCount"] == nil, "\(last)")

            // `Photos` may not be read either, and then the connection goes at `bb`: it and
            // the four directories after it fail, and the outcome keeps the first three in
            // the order the cycle met them. None of that is about a directory, so the
            // error kept for `Photos` stays as it was.
            await server.refuseListing(of: "Photos", with: .permissionDenied)
            _ = await detector.runCycle(forceFull: true)
            let photos = await runtime.listingErrors()
            #expect(
                await kept() == ["Photos: Permission denied."],
                "the refusal is kept as the listing error of `Photos` itself")
            await server.refuseListing(of: "bb", with: .connectionLost)
            application = await detector.runCycle(forceFull: true)
            let unreachable = ["bb", "ccc", "dddd", "eeeee", "Photos"].map {
                "could not list \($0): The server is unreachable."
            }
            #expect(application.errors == unreachable, "\(application.errors)")
            #expect(application.listedDirectories == 2, "the root and a")
            let stillKept = await runtime.listingErrors()
            #expect(stillKept == photos, "\(stillKept)")
            last = await lastCycle()
            #expect(
                last["errors"] as? [String]
                    == Array(unreachable.prefix(ChangeDetector.errorsReported)),
                "\(last)")
            #expect(last["errorCount"] as? Int == unreachable.count)
            #expect(last["directoriesListed"] as? Int == 2)

            // 30 of the 40 photos go, which the guard holds. When the re-check is due, the
            // connection goes at `Photos`: the cycle's own listing fails, and so does the
            // re-check's, which is the one that leaves the deletions held.
            await server.reconnect()
            await server.refuseListing(of: "bb", with: nil)
            await server.refuseListing(of: "Photos", with: nil)
            for index in 0 ..< 30 {
                try await fake.apply(
                    .delete(
                        path: try RelativePath(string: Self.file("Photos", index)),
                        recursive: false))
            }
            application = await detector.runCycle(forceFull: true)
            #expect(application.held == 30, "\(application.held)")
            #expect(await kept().isEmpty, "Photos listed, and its error went")
            await server.refuseListing(of: "Photos", with: .connectionLost)
            harness.clock.advance(MassDeletionGuard.firstRecheck)
            application = await detector.runCycle()
            #expect(
                application.errors == [
                    "could not list Photos: The server is unreachable.",
                    "re-checking the held deletions: could not list Photos: The server is unreachable.",
                ], "\(application.errors)")
            #expect(application.deleted == 0, "nothing is applied unread")
            #expect(try await runtime.heldReport().count == 30, "still held")
            #expect((await lastCycle())["errorCount"] as? Int == 2)
        }

        // MARK: The catch-up sweep stops on any connection failure

        /// The catch-up sweep tells a listing the connection failed from a directory's own
        /// failure as a cycle does (`isConnectionFailure`), so a listing that fails
        /// `.notAuthenticated` ends it as one that finds the server unreachable does
        /// (`aCatchUpSweepGoesOnPastADirectoryItCannotList`): every listing after it would
        /// meet the same. No listing throws `.notAuthenticated` through the transport the
        /// agent runs - the gate answers every failed attempt `.noConnection`, and
        /// `mapped` turns that into `.serverUnreachable` - so the transport throws it
        /// here, past the SFTP mapping.
        @Test func aCatchUpSweepStopsOnAnyConnectionFailure() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let directories = ["a", "bb", "ccc"]
            for directory in directories {
                try await Self.seed(fake, directory: directory, files: 1)
            }
            let server = PathRecordingTransport(fake)
            let runtime = try harness.makeRuntime(location: location, transport: server)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in directories {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }
            func indexed(_ path: String) async -> Bool {
                (try? await runtime.identifier(forPath: path)) != nil
            }

            for directory in directories {
                try await Self.create("\(directory)/one.txt", on: fake)
            }
            await server.refuseListing(
                of: "bb",
                withError: SSHDriveAgentError.notAuthenticated.asNSError("Could not authenticate."))
            await server.forget()
            let changes = try await runtime.runCatchUpSweep()
            #expect(changes == 1, "a/one.txt, found before the listing that failed")
            #expect(await indexed("a/one.txt"))
            #expect(!(await indexed("ccc/one.txt")), "nothing is listed after it")
            let listed = await server.listed
            #expect(listed == ["", "a", "bb"], "\(listed)")
        }

        // MARK: Fixtures

        /// Every `viewed` row in the index, by path, with the time it was enumerated at.
        static func viewedRows(_ runtime: LocationRuntime) async throws -> [String: Double] {
            var rows: [String: Double] = [:]
            for row in try await runtime.dumpRoots() where row.reason == RootReason.viewed.rawValue {
                rows[String(decoding: row.path, as: UTF8.self)] = row.lastSeen
            }
            return rows
        }

        static func create(_ path: String, on server: FakeTransport) async throws {
            try await server.apply(
                .createFile(
                    path: try RelativePath(string: path), contents: Data("\(path)\n".utf8),
                    mode: 0o644))
        }

        static func cacheRoot(_ index: Int) -> Data {
            Data(String(format: "cache/dir-%04d", index).utf8)
        }

        /// The same directory as `find` sees it in its argv: `./name`, never bare,
        /// because `find` has no portable `--` and would read a name starting with `-` as
        /// an option.
        static func argvRoot(_ index: Int) -> String {
            String(format: "./cache/dir-%04d", index)
        }

        static func file(_ directory: String, _ index: Int) -> String {
            String(format: "%@/item-%03d", directory, index)
        }

        static func seed(_ fake: FakeTransport, directory: String, files: Int) async throws {
            try await fake.apply(
                .createDirectory(path: try RelativePath(string: directory), mode: 0o755))
            for index in 0 ..< files {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: file(directory, index)),
                        contents: Data("f\(index)".utf8), mode: 0o644))
            }
        }
    }
}
